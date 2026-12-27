"""Distributed test scenarios T1-T10 for GatherSeat.

Safe (non-disruptive) scenarios: T1, T2, T3, T4, T8, T10
Fault-injection scenarios (require explicit --allow-fault-injection): T5, T6, T7, T9
"""

from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass, field
import statistics
import subprocess
import threading
import time
from typing import Any, Callable, Dict, List, Optional, Tuple
import uuid

from tests.distributed.client import AmqpHelper, DbInspector, GatherSeatHttpClient, HttpApiReply
from tests.distributed.config import ClusterConfig

FAULT_TEST_IDS = {"T5", "T6", "T7", "T9"}
READONLY_TEST_IDS = {"T8"}
SAFE_TEST_IDS = ["T1", "T2", "T3", "T4", "T8", "T10"]
ALL_TEST_IDS = ["T1", "T2", "T3", "T4", "T5", "T6", "T7", "T8", "T9", "T10"]
EXPLICIT_SUBTEST_IDS = {"T10A", "T10B"}

# Contract-permitted losing outcomes for T2C (same customer racing two restaurants/nodes in the same slot):
# - Primary: HTTP 409 MEMBER_SLOT_CONFLICT (explicit member check in book_table_at, 008_table_choice.sql:131-162)
# - Permitted fallback: HTTP 409 CONFLICT (MySQL 1062 uq_member_slot_active mapped in gw_db.erl:38-45 -> CreateBookingServlet.java:128)
CROSS_NODE_CONFLICT_OUTCOMES = ("MEMBER_SLOT_CONFLICT", "CONFLICT")
STRESS_LEGITIMATE_CONFLICT_OUTCOMES = ("TABLE_TAKEN", "CONFLICT", "NO_TABLE")


def classify_stress_replies(replies: List[HttpApiReply]) -> Dict[str, Any]:
    """Classify stress-tier HTTP responses into confirmed, legitimate conflicts, 202 UNKNOWN, client timeouts, and unexpected failures."""
    confirmed: List[HttpApiReply] = []
    legitimate_conflicts: List[HttpApiReply] = []
    unknown_202: List[HttpApiReply] = []
    client_timeouts: List[HttpApiReply] = []
    unexpected: List[Tuple[int, Optional[str]]] = []

    for r in replies:
        if r.status == 201 and r.outcome == "CONFIRMED":
            confirmed.append(r)
        elif r.status == 409 and r.outcome in STRESS_LEGITIMATE_CONFLICT_OUTCOMES:
            legitimate_conflicts.append(r)
        elif r.status == 202 and r.outcome == "UNKNOWN":
            unknown_202.append(r)
        elif r.status == 0 and r.outcome == "CLIENT_TIMEOUT":
            client_timeouts.append(r)
        else:
            unexpected.append((r.status, r.outcome))

    return {
        "confirmed": len(confirmed),
        "confirmed_reservation_ids": [
            int(r.body["data"]["reservationId"])
            for r in confirmed
            if isinstance(r.body.get("data"), dict) and r.body["data"].get("reservationId") is not None
        ],
        "legitimate_conflicts": len(legitimate_conflicts),
        "unknown_202": len(unknown_202),
        "client_timeouts": len(client_timeouts),
        "unexpected_failures": unexpected,
        "http_breakdown": dict(Counter(f"{r.status}:{r.outcome or 'NONE'}" for r in replies)),
    }


def validate_stress_tier_outcomes(
    concurrency: int,
    classification: Dict[str, Any],
    db_violations: List[str],
    db_metrics: Dict[str, int],
) -> None:
    """Enforce authoritative DB invariants and HTTP outcome rules for one T3 stress tier."""
    assert not db_violations, f"Tier N={concurrency} violated DB invariants: {db_violations}"
    assert db_metrics["confirmed_reservations"] == 1, (
        f"Tier N={concurrency}: DB confirmed={db_metrics['confirmed_reservations']} (expected 1)"
    )
    assert db_metrics["table_allocations"] == 1, (
        f"Tier N={concurrency}: DB allocations={db_metrics['table_allocations']} (expected 1)"
    )
    assert classification["confirmed"] <= 1, (
        f"Tier N={concurrency}: >1 HTTP 201 CONFIRMED ({classification['confirmed']})"
    )
    assert not classification["unexpected_failures"], (
        f"Tier N={concurrency}: unexpected HTTP/client failures {classification['unexpected_failures']} "
        f"(breakdown={classification['http_breakdown']})"
    )
    assert classification["client_timeouts"] == 0, (
        f"Tier N={concurrency}: {classification['client_timeouts']} client HTTP timeout(s) "
        f"(breakdown={classification['http_breakdown']})"
    )
    if concurrency <= 2:
        assert classification["unknown_202"] == 0, (
            f"Tier N={concurrency}: unexpected HTTP 202 UNKNOWN at baseline concurrency "
            f"(breakdown={classification['http_breakdown']})"
        )
    if classification["unknown_202"] == 0:
        assert classification["confirmed"] == 1, (
            f"Tier N={concurrency}: expected 1 HTTP 201 CONFIRMED when unknown_202=0, "
            f"got {classification['confirmed']} (breakdown={classification['http_breakdown']})"
        )
        assert classification["legitimate_conflicts"] == concurrency - 1, (
            f"Tier N={concurrency}: expected {concurrency - 1} legitimate conflicts, "
            f"got {classification['legitimate_conflicts']} (breakdown={classification['http_breakdown']})"
        )


def _worker_processed_count(health_url: str, restaurant_id: int, timeout: float = 3.0) -> Optional[int]:
    """Read-only lookup of a restaurant consumer's `processed` counter from Erlang /health."""
    try:
        reply = GatherSeatHttpClient("http://localhost", timeout=timeout).get_json(health_url)
        if reply.status not in (200, 503) or not isinstance(reply.body, dict):
            return None
        details = reply.body.get("workers", {}).get("details", [])
        for item in details:
            if int(item.get("restaurant_id", -1)) == restaurant_id:
                return int(item.get("processed", 0))
    except Exception:
        return None
    return None


def _wait_for_worker_drain(
    health_url: str,
    restaurant_id: int,
    expected_min_processed: Optional[int],
    timeout_sec: float = 20.0,
) -> float:
    """Wait until Erlang's restaurant consumer finishes draining queued commands after timeouts/202s."""
    t0 = time.perf_counter()
    if expected_min_processed is None:
        time.sleep(min(2.0, timeout_sec))
        return round(time.perf_counter() - t0, 2)

    deadline = time.monotonic() + timeout_sec
    last_count: Optional[int] = None
    stable_since: Optional[float] = None
    while time.monotonic() < deadline:
        cur = _worker_processed_count(health_url, restaurant_id)
        if cur is not None:
            if cur >= expected_min_processed:
                return round(time.perf_counter() - t0, 2)
            if cur == last_count:
                if stable_since is not None and (time.monotonic() - stable_since) >= 2.0:
                    return round(time.perf_counter() - t0, 2)
            else:
                last_count = cur
                stable_since = time.monotonic()
        time.sleep(0.25)
    return round(time.perf_counter() - t0, 2)


def validate_cross_node_conflict_outcomes(
    outcomes: List[Tuple[int, Optional[str]]]
) -> Tuple[Tuple[int, Optional[str]], Tuple[int, Optional[str]]]:
    """Validate T2C HTTP replies: exactly 1 (201, CONFIRMED) and 1 (409, MEMBER_SLOT_CONFLICT|CONFLICT).

    Returns (winner, loser) or raises AssertionError if the losing response is an unexpected status/code
    (such as 503, 500, 202, 400, 409 TABLE_TAKEN, or a second 201 CONFIRMED).
    """
    if len(outcomes) != 2:
        raise AssertionError(f"Expected exactly 2 cross-node responses, got {outcomes}")
    winners = [o for o in outcomes if o == (201, "CONFIRMED")]
    losers = [o for o in outcomes if o[0] == 409 and o[1] in CROSS_NODE_CONFLICT_OUTCOMES]
    if len(winners) != 1 or len(losers) != 1:
        raise AssertionError(
            f"Expected 1 (201, 'CONFIRMED') and 1 (409, {CROSS_NODE_CONFLICT_OUTCOMES}) "
            f"across Node A/B, got {outcomes}"
        )
    return winners[0], losers[0]


def validate_idempotent_replay_replies(
    replies: List[HttpApiReply], expected_count: int
) -> Tuple[int, int]:
    """Validate that ALL idempotent replay HTTP responses return 201 CONFIRMED with identical (reservationId, tableId)."""
    if len(replies) != expected_count:
        raise AssertionError(f"Expected {expected_count} replay replies, got {len(replies)}")
    bad = [(r.status, r.outcome) for r in replies if not (r.status == 201 and r.outcome == "CONFIRMED")]
    if bad:
        raise AssertionError(f"Expected all {expected_count} idempotent replays to return (201, 'CONFIRMED'), got failures: {bad}")
    pairs = {
        (int(r.body["data"]["reservationId"]), int(r.body["data"]["tableId"]))
        for r in replies
    }
    if len(pairs) != 1:
        raise AssertionError(f"Idempotent replays returned inconsistent (reservationId, tableId) pairs: {sorted(pairs)}")
    return next(iter(pairs))


@dataclass
class ScenarioResult:
    test_id: str
    title: str
    scope: str  # "full-distributed-e2e" | "broker-erlang-db" | "db-audit" | "fault-recovery"
    status: str  # "PASS" | "FAIL" | "SKIPPED"
    duration_sec: float = 0.0
    summary: str = ""
    details: Dict[str, Any] = field(default_factory=dict)
    assertions: List[str] = field(default_factory=list)
    error: Optional[str] = None


def latency_stats(values_ms: List[float]) -> Dict[str, float]:
    if not values_ms:
        return {}
    s = sorted(values_ms)
    p95_idx = min(len(s) - 1, max(0, int(round(0.95 * (len(s) - 1)))))
    return {
        "min_ms": round(s[0], 1),
        "median_ms": round(statistics.median(s), 1),
        "p95_ms": round(s[p95_idx], 1),
        "max_ms": round(s[-1], 1),
    }


def _require_fault_permission(cfg: ClusterConfig, test_id: str) -> None:
    if not cfg.allow_fault_injection:
        raise PermissionError(
            f"{test_id} is a fault-injection test and is blocked unless --allow-fault-injection is set."
        )


def _run_remote_action(cfg: ClusterConfig, host: str, cmd: str, prompt_label: str) -> None:
    """Execute a fault-injection action either via operator prompt (default) or SSH."""
    if cfg.manual_faults:
        print(f"\n[MANUAL FAULT ACTION] {prompt_label}")
        print(f"  Target host     : {cfg.ssh_user}@{host}")
        print(f"  On target host  : {cmd}")
        print(f"  Or via one-line : ssh {cfg.ssh_user}@{host} '{cmd}'")
        input("  Complete the action and confirm its output FIRST, then press ENTER to verify...")
    else:
        proc = subprocess.run(
            ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", f"{cfg.ssh_user}@{host}", cmd],
            capture_output=True,
            text=True,
            check=False,
        )
        if proc.returncode != 0:
            raise RuntimeError(
                f"Remote SSH command failed on {host} (rc={proc.returncode}): {proc.stderr.strip()}"
            )


def _wait_worker_health(
    url: str,
    predicate: Callable[[Dict[str, Any]], bool],
    timeout_sec: float = 45.0,
) -> Dict[str, Any]:
    client = GatherSeatHttpClient("http://localhost", timeout=3.0)
    deadline = time.monotonic() + timeout_sec
    last_body: Dict[str, Any] = {}
    while time.monotonic() < deadline:
        try:
            reply = client.get_json(url)
            if reply.status in (200, 503) and reply.body:
                last_body = reply.body
                if predicate(reply.body):
                    return reply.body
        except Exception:
            pass
        time.sleep(1.0)
    raise TimeoutError(f"Worker {url} did not satisfy expected health state within {timeout_sec}s: {last_body}")


class SessionPool:
    """Lazily creates and reuses isolated authenticated HTTP customer sessions for one test run."""

    def __init__(self, cfg: ClusterConfig, db: DbInspector, run_id: str):
        self.cfg = cfg
        self.db = db
        self.run_id = run_id
        self.password = f"DistTest#{run_id[:8]}"
        self._sessions: List[GatherSeatHttpClient] = []
        self._lock = threading.Lock()

    def ensure(self, count: int) -> List[GatherSeatHttpClient]:
        with self._lock:
            missing = count - len(self._sessions)
            if missing <= 0:
                return list(self._sessions[:count])
            start_idx = len(self._sessions)

        def create_one(idx: int) -> GatherSeatHttpClient:
            email = f"dist-test-{self.run_id}-{idx}@example.test"
            cli = GatherSeatHttpClient(self.cfg.web_base_url, timeout=self.cfg.http_timeout_sec)
            cli.register(f"Dist Test {idx}", email, self.password)
            self.db.lookup_user_id(email)
            return cli

        # Keep registration setup gentle (4 workers) so 1-vCPU BCrypt never saturates Tomcat.
        with ThreadPoolExecutor(max_workers=4) as pool:
            created = list(pool.map(create_one, range(start_idx, start_idx + missing)))

        with self._lock:
            self._sessions.extend(created)
            return list(self._sessions[:count])


def run_t1_e2e_dual_node(cfg: ClusterConfig, db: DbInspector, pool: SessionPool) -> ScenarioResult:
    """T1: End-to-end Java -> RabbitMQ -> Erlang (Node A & Node B) -> MySQL booking & cancel."""
    t0 = time.perf_counter()
    assertions: List[str] = []
    probe = GatherSeatHttpClient(cfg.web_base_url, timeout=cfg.http_timeout_sec)

    web_health = probe.get_json("/api/health")
    assert web_health.status == 200, f"/api/health returned HTTP {web_health.status}"
    assert web_health.body.get("data", {}).get("status") == "UP", f"Web health not UP: {web_health.body}"
    assert web_health.body.get("data", {}).get("database", {}).get("up") is True
    assertions.append("Java /api/health reports UP with database.up=true")

    node_a_h = probe.get_json(cfg.node_a_health_url)
    node_b_h = probe.get_json(cfg.node_b_health_url)
    assert node_a_h.status == 200 and node_a_h.body.get("status") == "UP", f"Node A unhealthy: {node_a_h.body}"
    assert node_b_h.status == 200 and node_b_h.body.get("status") == "UP", f"Node B unhealthy: {node_b_h.body}"
    assertions.append(
        f"Node A ({node_a_h.body.get('node')}) and Node B ({node_b_h.body.get('node')}) both report UP"
    )

    rest_a = cfg.node_a_restaurants[0]
    rest_b = cfg.node_b_restaurants[0]
    slot_a = db.create_isolated_slot([rest_a])
    slot_b = db.create_isolated_slot([rest_b])
    user_a_reg, user_b = pool.ensure(2)

    # Verify explicit POST /login authentication (fresh session + CSRF rotation) for user_a
    user_a = GatherSeatHttpClient(cfg.web_base_url, timeout=cfg.http_timeout_sec)
    user_a.login(user_a_reg.email, pool.password)
    assertions.append("Customer registration (POST /register) and fresh login authentication (POST /login) verified")

    def verify_node_lifecycle(
        label: str, cli: GatherSeatHttpClient, restaurant_id: int, slot_id: int
    ) -> Tuple[HttpApiReply, int]:
        book_rep = cli.book(restaurant_id, slot_id, guests=2)
        assert book_rep.status == 201 and book_rep.outcome == "CONFIRMED", f"{label} booking failed: {book_rep}"
        res_id = int(book_rep.body["data"]["reservationId"])

        list_before = cli.my_bookings()
        assert list_before.status == 200, f"{label} /api/my-bookings failed: {list_before}"
        assert any(
            b["id"] == res_id and b["owned"] is True and b.get("status") == "CONFIRMED"
            for b in list_before.body.get("data", [])
        ), f"{label} reservation {res_id} missing or not CONFIRMED in /api/my-bookings"

        viol_before, metrics_before = db.check_slot_invariants(slot_id, restaurant_id=restaurant_id)
        assert not viol_before, f"{label} DB invariants violated after booking: {viol_before}"
        assert metrics_before["confirmed_reservations"] == 1 and metrics_before["table_allocations"] == 1, (
            f"{label} expected 1 confirmed reservation & 1 allocation after booking, got {metrics_before}"
        )
        state_before = db.get_reservation_state(res_id)
        assert state_before is not None and state_before["status"] == "CONFIRMED", (
            f"{label} reservation {res_id} not CONFIRMED in MySQL: {state_before}"
        )
        assert state_before["restaurant_id"] == restaurant_id and state_before["slot_id"] == slot_id, (
            f"{label} reservation {res_id} mismatched restaurant/slot: {state_before}"
        )
        assert state_before["allocation_count"] == 1, (
            f"{label} reservation {res_id} missing table_allocation: {state_before}"
        )

        cancel_rep = cli.cancel_booking(res_id)
        assert cancel_rep.status == 200 and cancel_rep.outcome == "CANCELLED", f"{label} cancel failed: {cancel_rep}"

        state_after = db.get_reservation_state(res_id)
        assert state_after is not None and state_after["status"] == "CANCELLED", (
            f"{label} reservation {res_id} not CANCELLED in MySQL after cancel: {state_after}"
        )
        assert state_after["allocation_count"] == 0, (
            f"{label} table_allocation still present after cancel: {state_after}"
        )
        viol_after, metrics_after = db.check_slot_invariants(slot_id, restaurant_id=restaurant_id)
        assert not viol_after, f"{label} DB invariants violated after cancel: {viol_after}"
        assert metrics_after["confirmed_reservations"] == 0 and metrics_after["table_allocations"] == 0, (
            f"{label} expected 0 confirmed reservations & 0 allocations after cancel, got {metrics_after}"
        )

        list_after = cli.my_bookings()
        assert list_after.status == 200, f"{label} post-cancel /api/my-bookings failed: {list_after}"
        assert any(
            b["id"] == res_id and b["owned"] is True and b.get("status") == "CANCELLED"
            for b in list_after.body.get("data", [])
        ), f"{label} reservation {res_id} not shown as CANCELLED in /api/my-bookings"

        assertions.append(
            f"{label} (restaurant {restaurant_id}): HTTP book -> My Bookings (CONFIRMED) -> "
            f"MySQL (CONFIRMED, alloc=1) -> cancel -> MySQL (CANCELLED, alloc=0) -> My Bookings (CANCELLED) verified"
        )
        return book_rep, res_id

    r_a, res_a_id = verify_node_lifecycle("Node A", user_a, rest_a, slot_a)
    r_b, res_b_id = verify_node_lifecycle("Node B", user_b, rest_b, slot_b)

    return ScenarioResult(
        test_id="T1",
        title="End-to-End Dual-Node Flow (Java -> RabbitMQ -> Erlang A/B -> MySQL)",
        scope="full-distributed-e2e",
        status="PASS",
        duration_sec=round(time.perf_counter() - t0, 2),
        summary=f"Verified full HTTP register/login/book/list/cancel and MySQL state lifecycle on Node A (rest {rest_a}) and Node B (rest {rest_b}).",
        details={
            "node_a_book_ms": round(r_a.elapsed_ms, 1),
            "node_b_book_ms": round(r_b.elapsed_ms, 1),
            "node_a_restaurant": rest_a,
            "node_b_restaurant": rest_b,
            "node_a_reservation_id": res_a_id,
            "node_b_reservation_id": res_b_id,
        },
        assertions=assertions,
    )


def run_t2_concurrent_table_and_cross_node(
    cfg: ClusterConfig, db: DbInspector, pool: SessionPool
) -> ScenarioResult:
    """T2: Same physical table race, multi-table capacity accuracy, and cross-node member conflict."""
    t0 = time.perf_counter()
    assertions: List[str] = []
    rest_a = cfg.node_a_restaurants[0]
    rest_b = cfg.node_b_restaurants[0]
    tables_a = db.get_tables(rest_a)
    tables_b = db.get_tables(rest_b)
    assert tables_a and tables_b, "Restaurants must have seeded tables"

    racers_2a = max(2, cfg.concurrent_table_racers)
    fitting_b = [t for t in tables_b if t[2] >= 2]
    n_racers_b = (
        len(fitting_b) + 5
        if cfg.allow_large_stress
        else min(max(2, cfg.concurrent_table_racers), len(fitting_b) + 1)
    )
    sessions = pool.ensure(max(racers_2a, n_racers_b, 2))

    # 2A. Exact same physical table on Node A (racers_2a distinct customers targeting table_id explicitly)
    target_table_a = tables_a[0][0]
    slot_2a = db.create_isolated_slot([rest_a])
    barrier_a = threading.Barrier(racers_2a)

    def race_same_table(cli: GatherSeatHttpClient) -> HttpApiReply:
        barrier_a.wait(timeout=20)
        return cli.book(rest_a, slot_2a, guests=2, table_id=target_table_a)

    with ThreadPoolExecutor(max_workers=racers_2a) as ex:
        replies_a = list(ex.map(race_same_table, sessions[:racers_2a]))

    confirmed_a = [r for r in replies_a if r.status == 201 and r.outcome == "CONFIRMED"]
    refused_a = [r for r in replies_a if r.status == 409 and r.outcome in ("TABLE_TAKEN", "CONFLICT", "NO_TABLE")]
    viol_a, metrics_a = db.check_slot_invariants(slot_2a, rest_a, expected_single_table_id=target_table_a)
    assert len(confirmed_a) == 1, f"Expected 1 confirmation for table {target_table_a}, got {len(confirmed_a)}"
    assert len(refused_a) == racers_2a - 1, f"Expected {racers_2a - 1} clean refusals, got {[(r.status, r.outcome) for r in replies_a]}"
    assert not viol_a, f"Physical allocation invariant failed: {viol_a}"
    assertions.append(
        f"2A: {racers_2a} racers for physical table {target_table_a} (Node A) -> 1 CONFIRMED, {racers_2a - 1} refused, 0 double-booked"
    )

    # 2B. Whole-restaurant auto-table allocation on Node B (proves multiple tables -> distinct physical table_ids, NOT double-booking)
    slot_2b = db.create_isolated_slot([rest_b])
    barrier_b = threading.Barrier(n_racers_b)

    def race_restaurant_b(cli: GatherSeatHttpClient) -> HttpApiReply:
        barrier_b.wait(timeout=20)
        return cli.book(rest_b, slot_2b, guests=2, table_id=None)

    with ThreadPoolExecutor(max_workers=n_racers_b) as ex:
        replies_b = list(ex.map(race_restaurant_b, sessions[:n_racers_b]))

    expected_b = min(n_racers_b, len(fitting_b))
    confirmed_b = [r for r in replies_b if r.status == 201 and r.outcome == "CONFIRMED"]
    viol_b, metrics_b = db.check_slot_invariants(slot_2b, rest_b, max_fitting_tables=len(fitting_b))
    assert len(confirmed_b) == expected_b, (
        f"Expected {expected_b} confirmations across {len(fitting_b)} fitting tables on rest {rest_b}, "
        f"got {len(confirmed_b)}"
    )
    assert metrics_b["distinct_physical_tables"] == expected_b
    assert not viol_b, f"Multi-table invariants failed: {viol_b}"
    assertions.append(
        f"2B: {n_racers_b} racers on multi-table rest {rest_b} (Node B, {len(fitting_b)} fitting tables) -> "
        f"{len(confirmed_b)} CONFIRMED on {metrics_b['distinct_physical_tables']} distinct physical tables, 0 double-booked"
    )

    # 2C. Cross-node single-member conflict (same customer simultaneously books Node A & Node B for same slot)
    slot_2c = db.create_isolated_slot([rest_a, rest_b])
    single_user = sessions[0]
    barrier_c = threading.Barrier(2)

    def book_on(rid: int) -> HttpApiReply:
        barrier_c.wait(timeout=20)
        return single_user.book(rid, slot_2c, guests=2)

    with ThreadPoolExecutor(max_workers=2) as ex:
        fa = ex.submit(book_on, rest_a)
        fb = ex.submit(book_on, rest_b)
        ra, rb = fa.result(), fb.result()

    outcomes_c = [(ra.status, ra.outcome), (rb.status, rb.outcome)]
    _winner_c, loser_c = validate_cross_node_conflict_outcomes(outcomes_c)
    viol_c, metrics_c = db.check_slot_invariants(slot_2c)
    assert metrics_c["confirmed_reservations"] == 1 and metrics_c["table_allocations"] == 1 and not viol_c, (
        f"Cross-node DB invariant failure: metrics={metrics_c}, violations={viol_c}"
    )
    assertions.append(
        f"2C: Same customer racing Node A (rest {rest_a}) vs Node B (rest {rest_b}) -> "
        f"1 (201, CONFIRMED), 1 ({loser_c[0]}, {loser_c[1]}), DB confirmed=1, allocations=1"
    )

    return ScenarioResult(
        test_id="T2",
        title="Concurrent Same-Table, Multi-Table Capacity & Cross-Node Member Isolation",
        scope="full-distributed-e2e",
        status="PASS",
        duration_sec=round(time.perf_counter() - t0, 2),
        summary="Verified physical table uniqueness, exact K-table multi-table filling, and cross-node member exclusion.",
        details={
            "single_table_metrics": metrics_a,
            "multi_table_metrics": metrics_b,
            "cross_node_outcomes": sorted(outcomes_c),
            "cross_node_loser": loser_c,
            "cross_node_metrics": metrics_c,
        },
        assertions=assertions,
    )


def run_t3_stress_10_25_50_100(
    cfg: ClusterConfig, db: DbInspector, pool: SessionPool
) -> ScenarioResult:
    """T3: Double-booking prevention under configured concurrency tiers (2 by default on university; 10/25/50/100 with --allow-large-stress)."""
    cfg.validate_stress_approval()
    t0 = time.perf_counter()
    max_n = max(cfg.stress_tiers)
    sessions = pool.ensure(max_n)
    rest_a = cfg.node_a_restaurants[0]
    rest_b = cfg.node_b_restaurants[0]
    tables_a = [t for t in db.get_tables(rest_a) if t[2] >= 2]
    tables_b = [t for t in db.get_tables(rest_b) if t[2] >= 2]
    assert tables_a and tables_b, f"Restaurants {rest_a} and {rest_b} must each have a table with capacity >= 2"
    table_a = tables_a[0][0]
    table_b = tables_b[0][0]

    # Single-tier runs (including default N=2) explicitly exercise BOTH Node A and Node B;
    # multi-tier runs alternate Node A and Node B across tiers so both nodes undergo stress.
    if len(cfg.stress_tiers) == 1:
        n_only = cfg.stress_tiers[0]
        tier_plan = [
            (n_only, rest_a, table_a, "Node A", cfg.node_a_health_url),
            (n_only, rest_b, table_b, "Node B", cfg.node_b_health_url),
        ]
    else:
        tier_plan = [
            (
                (n, rest_a, table_a, "Node A", cfg.node_a_health_url)
                if idx % 2 == 0
                else (n, rest_b, table_b, "Node B", cfg.node_b_health_url)
            )
            for idx, n in enumerate(cfg.stress_tiers)
        ]

    tier_reports: List[Dict[str, Any]] = []
    assertions: List[str] = []
    verified_slots: List[Tuple[int, int, int, str, int]] = []

    for n, rid, tid, node_label, health_url in tier_plan:
        slot_id = db.create_isolated_slot([rid])
        processed_before = _worker_processed_count(health_url, rid)
        barrier = threading.Barrier(n)

        def fire(cli: GatherSeatHttpClient) -> HttpApiReply:
            barrier.wait(timeout=30)
            req_t0 = time.perf_counter()
            try:
                return cli.book(rid, slot_id, guests=2, table_id=tid)
            except TimeoutError as exc:
                return HttpApiReply(
                    status=0,
                    body={"data": {"outcome": "CLIENT_TIMEOUT"}},
                    raw_text=str(exc),
                    elapsed_ms=(time.perf_counter() - req_t0) * 1000.0,
                )
            except Exception as exc:
                outcome = "CLIENT_TIMEOUT" if "timed out" in str(exc).lower() else "CLIENT_ERROR"
                return HttpApiReply(
                    status=0,
                    body={"data": {"outcome": outcome}},
                    raw_text=str(exc),
                    elapsed_ms=(time.perf_counter() - req_t0) * 1000.0,
                )

        tier_start = time.perf_counter()
        with ThreadPoolExecutor(max_workers=n) as ex:
            replies = list(ex.map(fire, sessions[:n]))
        tier_elapsed = round(time.perf_counter() - tier_start, 2)

        classification = classify_stress_replies(replies)
        drain_wait_sec = 0.0
        if classification["unknown_202"] > 0 or classification["client_timeouts"] > 0:
            expected_proc = (processed_before + n) if processed_before is not None else None
            drain_wait_sec = _wait_for_worker_drain(
                health_url, rid, expected_proc, timeout_sec=max(15.0, n * 0.35)
            )

        viol, db_metrics = db.check_slot_invariants(slot_id, rid, expected_single_table_id=tid)
        validate_stress_tier_outcomes(n, classification, viol, db_metrics)

        if classification["confirmed_reservation_ids"]:
            win_id = classification["confirmed_reservation_ids"][0]
            win_state = db.get_reservation_state(win_id)
            assert win_state is not None and win_state["status"] == "CONFIRMED", (
                f"Tier N={n} ({node_label}): winning reservation {win_id} not CONFIRMED: {win_state}"
            )
            assert win_state["table_id"] == tid and win_state["slot_id"] == slot_id and win_state["allocation_count"] == 1, (
                f"Tier N={n} ({node_label}): winning reservation {win_id} allocation mismatch: {win_state}"
            )

        verified_slots.append((slot_id, rid, tid, node_label, n))
        tier_reports.append({
            "concurrency": n,
            "node": node_label,
            "restaurant_id": rid,
            "table_id": tid,
            "slot_id": slot_id,
            "wall_sec": tier_elapsed,
            "drain_wait_sec": drain_wait_sec,
            "confirmed_http": classification["confirmed"],
            "legitimate_conflicts": classification["legitimate_conflicts"],
            "unknown_202": classification["unknown_202"],
            "client_timeouts": classification["client_timeouts"],
            "unexpected_failures": classification["unexpected_failures"],
            "http_breakdown": classification["http_breakdown"],
            "latency": latency_stats([r.elapsed_ms for r in replies]),
            "db_metrics": db_metrics,
        })
        assertions.append(
            f"N={n} ({node_label}, rest {rid}, table {tid}): DB confirmed=1, allocations=1, "
            f"confirmed_http={classification['confirmed']}, conflicts={classification['legitimate_conflicts']}, "
            f"unknown_202={classification['unknown_202']}, unexpected=0, breakdown={classification['http_breakdown']}"
        )

    # Post-stress re-verification across all tier slots (confirms no late arrivals corrupted earlier tiers)
    for slot_id, rid, tid, node_label, n in verified_slots:
        viol_post, metrics_post = db.check_slot_invariants(slot_id, rid, expected_single_table_id=tid)
        assert not viol_post and metrics_post["confirmed_reservations"] == 1 and metrics_post["table_allocations"] == 1, (
            f"Post-stress invariant drift on {node_label} N={n} slot {slot_id}: viol={viol_post}, metrics={metrics_post}"
        )

    nodes_tested = sorted({entry[3] for entry in tier_plan})
    return ScenarioResult(
        test_id="T3",
        title=f"Double-Booking Stress Test (Tiers: {cfg.stress_tiers})",
        scope="full-distributed-e2e",
        status="PASS",
        duration_sec=round(time.perf_counter() - t0, 2),
        summary=f"Zero double-bookings across tiers {cfg.stress_tiers} on {', '.join(nodes_tested)}.",
        details={"tiers": tier_reports, "nodes_tested": nodes_tested},
        assertions=assertions,
    )


def run_t4_idempotency(cfg: ClusterConfig, db: DbInspector, pool: SessionPool) -> ScenarioResult:
    """T4: Sequential replay, parameter-tamper refusal, concurrent replay, and cancel idempotency on Node A & Node B."""
    t0 = time.perf_counter()
    assertions: List[str] = []
    rest_a = cfg.node_a_restaurants[0]
    rest_b = cfg.node_b_restaurants[0]
    (user,) = pool.ensure(1)
    replay_threads = 10 if cfg.allow_large_stress else 2

    def verify_node_idempotency(label: str, tag: str, restaurant_id: int) -> Dict[str, int]:
        # 1. Sequential replay (5x identical requestId) on an isolated single-restaurant slot
        slot_seq = db.create_isolated_slot([restaurant_id])
        token = f"idem-{tag}-{uuid.uuid4().hex[:14]}"
        seq_replies = [user.book(restaurant_id, slot_seq, guests=2, request_id=token) for _ in range(5)]
        res_id, table_id = validate_idempotent_replay_replies(seq_replies, expected_count=5)

        viol_seq, metrics_seq = db.check_slot_invariants(slot_seq, restaurant_id)
        assert not viol_seq and metrics_seq["confirmed_reservations"] == 1 and metrics_seq["table_allocations"] == 1, (
            f"{label} sequential replay DB invariant failure: violations={viol_seq}, metrics={metrics_seq}"
        )
        state_seq = db.get_reservation_state(res_id)
        assert state_seq is not None and state_seq["status"] == "CONFIRMED" and state_seq["guests"] == 2, (
            f"{label} unexpected reservation state after sequential replay: {state_seq}"
        )
        assert state_seq["restaurant_id"] == restaurant_id and state_seq["slot_id"] == slot_seq and state_seq["allocation_count"] == 1, (
            f"{label} mismatched restaurant/slot/allocation after sequential replay: {state_seq}"
        )
        assertions.append(
            f"{label} (rest {restaurant_id}) sequential replay: 5x identical requestId -> "
            f"same reservationId={res_id}, tableId={table_id}, DB confirmed=1, alloc=1"
        )

        # 2. Parameter-tampered replay with same requestId -> HTTP 409 REJECTED & zero DB mutation
        tampered = user.book(restaurant_id, slot_seq, guests=4, request_id=token)
        assert tampered.status == 409 and tampered.outcome == "REJECTED", (
            f"{label} tampered replay not refused with 409 REJECTED: {tampered}"
        )
        viol_tamp, metrics_tamp = db.check_slot_invariants(slot_seq, restaurant_id)
        state_tamp = db.get_reservation_state(res_id)
        assert not viol_tamp and metrics_tamp["confirmed_reservations"] == 1 and metrics_tamp["table_allocations"] == 1, (
            f"{label} tampered replay mutated DB slot state: violations={viol_tamp}, metrics={metrics_tamp}"
        )
        assert state_tamp is not None and state_tamp["guests"] == 2 and state_tamp["status"] == "CONFIRMED", (
            f"{label} tampered replay mutated reservation row: {state_tamp}"
        )
        assertions.append(
            f"{label} (rest {restaurant_id}) payload tamper: reused requestId with guests=4 -> 409 REJECTED, DB unchanged (guests=2)"
        )

        # 3. Concurrent replay (2 threads default on university; 10 with --allow-large-stress)
        slot_conc = db.create_isolated_slot([restaurant_id])
        conc_token = f"idemc-{tag}-{uuid.uuid4().hex[:13]}"
        barrier = threading.Barrier(replay_threads)

        def fire_same() -> HttpApiReply:
            barrier.wait(timeout=20)
            return user.book(restaurant_id, slot_conc, guests=2, request_id=conc_token)

        with ThreadPoolExecutor(max_workers=replay_threads) as ex:
            conc_replies = [f.result() for f in [ex.submit(fire_same) for _ in range(replay_threads)]]

        conc_res_id, conc_table_id = validate_idempotent_replay_replies(conc_replies, expected_count=replay_threads)
        viol_conc, metrics_conc = db.check_slot_invariants(slot_conc, restaurant_id)
        assert not viol_conc and metrics_conc["confirmed_reservations"] == 1 and metrics_conc["table_allocations"] == 1, (
            f"{label} concurrent replay created duplicate DB state: violations={viol_conc}, metrics={metrics_conc}"
        )
        assertions.append(
            f"{label} (rest {restaurant_id}) concurrent replay: {replay_threads}x simultaneous requestId -> "
            f"all 201 CONFIRMED with identical reservationId={conc_res_id}, tableId={conc_table_id}, DB confirmed=1, alloc=1"
        )

        # 4. Cancel idempotency + post-cancel MySQL allocation release check
        c_tok = f"cidem-{tag}-{uuid.uuid4().hex[:13]}"
        c1 = user.cancel_booking(res_id, request_id=c_tok)
        c2 = user.cancel_booking(res_id, request_id=c_tok)
        assert c1.status == 200 and c1.outcome == "CANCELLED", f"{label} first cancel failed: {c1}"
        assert c2.status == 200 and c2.outcome == "ALREADY_CANCELLED", f"{label} repeat cancel failed: {c2}"
        state_after = db.get_reservation_state(res_id)
        viol_after, metrics_after = db.check_slot_invariants(slot_seq, restaurant_id)
        assert state_after is not None and state_after["status"] == "CANCELLED" and state_after["allocation_count"] == 0, (
            f"{label} post-cancel DB state invalid: {state_after}"
        )
        assert not viol_after and metrics_after["confirmed_reservations"] == 0 and metrics_after["table_allocations"] == 0, (
            f"{label} post-cancel slot invariants invalid: violations={viol_after}, metrics={metrics_after}"
        )
        assertions.append(
            f"{label} (rest {restaurant_id}) cancel idempotency: CANCELLED -> ALREADY_CANCELLED, DB CANCELLED & alloc=0"
        )
        return {
            "restaurant_id": restaurant_id,
            "sequential_reservation_id": res_id,
            "concurrent_reservation_id": conc_res_id,
        }

    node_a_details = verify_node_idempotency("Node A", "a", rest_a)
    node_b_details = verify_node_idempotency("Node B", "b", rest_b)

    return ScenarioResult(
        test_id="T4",
        title="Idempotency Under Sequential & Concurrent Replays (Node A & Node B)",
        scope="full-distributed-e2e",
        status="PASS",
        duration_sec=round(time.perf_counter() - t0, 2),
        summary=(
            f"Verified 5x sequential replay, tamper rejection (409 REJECTED), {replay_threads}-way concurrent replay, "
            f"and cancel idempotency on both Node A (rest {rest_a}) and Node B (rest {rest_b})."
        ),
        details={
            "replay_threads": replay_threads,
            "node_a": node_a_details,
            "node_b": node_b_details,
        },
        assertions=assertions,
    )


def _consumer_detail(health_body: Dict[str, Any], restaurant_id: int) -> Dict[str, Any]:
    for item in health_body.get("workers", {}).get("details", []):
        if int(item.get("restaurant_id", -1)) == restaurant_id:
            return item
    return {}


def run_t5_erlang_consumer_crash(
    cfg: ClusterConfig, db: DbInspector, pool: SessionPool
) -> ScenarioResult:
    """T5 (Fault Injection): Kill gw_consumer process on Node A and verify OTP supervisor restart."""
    _require_fault_permission(cfg, "T5")
    t0 = time.perf_counter()
    assertions: List[str] = []
    probe = GatherSeatHttpClient(cfg.web_base_url, timeout=cfg.http_timeout_sec)
    rest_a = cfg.node_a_restaurants[0]

    web_before = probe.get_json("/api/health")
    assert web_before.status == 200 and web_before.body.get("data", {}).get("status") == "UP", (
        f"Java /api/health not UP before T5: {web_before.body}"
    )
    before = probe.get_json(cfg.node_a_health_url).body
    node_b_before = probe.get_json(cfg.node_b_health_url).body
    assert before.get("status") == "UP", f"Node A not UP before T5: {before}"
    assert node_b_before.get("status") == "UP", f"Node B not UP before T5: {node_b_before}"

    before_restarts = int(before["workers"]["restarts_total"])
    node_b_restarts_before = int(node_b_before["workers"]["restarts_total"])
    detail_before = _consumer_detail(before, rest_a)
    before_consumer_restarts = int(detail_before.get("restarts", 0))
    pid_before = detail_before.get("pid")
    sibling_restarts_before = {
        int(d["restaurant_id"]): int(d.get("restarts", 0))
        for d in before.get("workers", {}).get("details", [])
        if int(d.get("restaurant_id", -1)) != rest_a
    }

    _run_remote_action(
        cfg,
        cfg.node_a_host,
        (
            "cd /opt/gatherseat-worker && "
            "sudo -u gatherseat HOME=/var/lib/gatherseat-worker "
            "/opt/gatherseat-worker/bin/gatherseat_worker eval "
            f'"case whereis(gw_consumer_{rest_a}) of Pid when is_pid(Pid) -> exit(Pid, kill), {{killed, Pid}}; undefined -> not_found end."'
        ),
        (
            f"Kill ONLY Erlang consumer gw_consumer_{rest_a} on Node A ({cfg.node_a_host}) — no services stopped "
            f"[baseline pid={pid_before}, consumer_restarts={before_consumer_restarts}, restarts_total={before_restarts}; "
            "wait for {killed,<...>} output BEFORE pressing ENTER]"
        ),
    )

    def _recovered(h: Dict[str, Any]) -> bool:
        if h.get("status") != "UP":
            return False
        if int(h.get("workers", {}).get("restarts_total", 0)) <= before_restarts:
            return False
        d = _consumer_detail(h, rest_a)
        if not d:
            return False
        if int(d.get("restarts", 0)) <= before_consumer_restarts:
            return False
        if pid_before is not None and d.get("pid") == pid_before:
            return False
        return d.get("ready") is True and d.get("consuming") is True

    after = _wait_worker_health(cfg.node_a_health_url, _recovered, timeout_sec=45.0)
    after_restarts = int(after["workers"]["restarts_total"])
    detail_after = _consumer_detail(after, rest_a)
    after_consumer_restarts = int(detail_after.get("restarts", 0))
    pid_after = detail_after.get("pid")
    if pid_before is not None and pid_after is not None:
        assert pid_after != pid_before, f"gw_consumer_{rest_a} PID did not change after kill ({pid_before})"
    assert detail_after.get("ready") is True and detail_after.get("consuming") is True, (
        f"gw_consumer_{rest_a} not ready/consuming after restart: {detail_after}"
    )
    sibling_restarts_after = {
        int(d["restaurant_id"]): int(d.get("restarts", 0))
        for d in after.get("workers", {}).get("details", [])
        if int(d.get("restaurant_id", -1)) != rest_a
    }
    assert sibling_restarts_after == sibling_restarts_before, (
        f"Sibling consumers on Node A unexpectedly restarted: {sibling_restarts_before} -> {sibling_restarts_after}"
    )

    node_b_after = probe.get_json(cfg.node_b_health_url).body
    assert node_b_after.get("status") == "UP", f"Node B unhealthy after Node A consumer crash: {node_b_after}"
    assert int(node_b_after["workers"]["restarts_total"]) == node_b_restarts_before, (
        f"Node B restarts unexpectedly changed: {node_b_restarts_before} -> {node_b_after['workers']['restarts_total']}"
    )
    web_after = probe.get_json("/api/health")
    assert web_after.status == 200 and web_after.body.get("data", {}).get("status") == "UP", (
        f"Java /api/health not UP after T5 recovery: {web_after.body}"
    )
    assertions.append(
        f"OTP supervisor restarted gw_consumer_{rest_a}: consumer restarts {before_consumer_restarts} -> {after_consumer_restarts} "
        f"(restarts_total {before_restarts} -> {after_restarts}), PID {pid_before} -> {pid_after}; "
        f"sibling Node A consumers, Node B & Java /api/health remained UP"
    )

    slot_id = db.create_isolated_slot([rest_a])
    (user,) = pool.ensure(1)
    reply = user.book(rest_a, slot_id, guests=2)
    assert reply.status == 201 and reply.outcome == "CONFIRMED", f"Post-crash booking failed: {reply}"
    res_id = int(reply.body["data"]["reservationId"])

    viol_b, metrics_b = db.check_slot_invariants(slot_id, rest_a)
    state_b = db.get_reservation_state(res_id)
    assert not viol_b and metrics_b["confirmed_reservations"] == 1 and metrics_b["table_allocations"] == 1, (
        f"Post-crash booking DB invariants failed: viol={viol_b}, metrics={metrics_b}"
    )
    assert state_b is not None and state_b["status"] == "CONFIRMED" and state_b["allocation_count"] == 1, (
        f"Post-crash reservation state invalid: {state_b}"
    )

    cancel_rep = user.cancel_booking(res_id)
    assert cancel_rep.status == 200 and cancel_rep.outcome == "CANCELLED", f"Post-crash cancel failed: {cancel_rep}"
    state_c = db.get_reservation_state(res_id)
    viol_c, metrics_c = db.check_slot_invariants(slot_id, rest_a)
    assert state_c is not None and state_c["status"] == "CANCELLED" and state_c["allocation_count"] == 0
    assert not viol_c and metrics_c["confirmed_reservations"] == 0 and metrics_c["table_allocations"] == 0
    assertions.append(
        f"Post-crash HTTP book (res {res_id}, DB CONFIRMED/alloc=1) and cancel (DB CANCELLED/alloc=0) verified on Node A"
    )

    return ScenarioResult(
        test_id="T5",
        title="Erlang Consumer Crash & OTP Supervisor Recovery",
        scope="fault-recovery",
        status="PASS",
        duration_sec=round(time.perf_counter() - t0, 2),
        summary=(
            f"Verified OTP supervisor restarted killed consumer gw_consumer_{rest_a} on Node A "
            f"({before_restarts} -> {after_restarts}) without stopping any shared service, and verified post-recovery book/cancel in MySQL."
        ),
        details={
            "restarts_before": before_restarts,
            "restarts_after": after_restarts,
            "pid_before": pid_before,
            "pid_after": pid_after,
            "post_crash_reservation_id": res_id,
        },
        assertions=assertions,
    )


def _wait_worker_offline(url: str, timeout_sec: float = 15.0) -> None:
    """Wait until a stopped Erlang worker's /health endpoint is genuinely unreachable."""
    client = GatherSeatHttpClient("http://localhost", timeout=2.0)
    deadline = time.monotonic() + timeout_sec
    while time.monotonic() < deadline:
        try:
            reply = client.get_json(url)
            if reply.status not in (200, 503):
                return
        except Exception:
            return
        time.sleep(0.5)
    raise TimeoutError(
        f"Worker {url} is still responding after {timeout_sec}s; confirm `systemctl stop gatherseat-worker` completed before pressing ENTER."
    )


def run_t6_t7_node_offline_and_recovery(
    cfg: ClusterConfig, db: DbInspector, pool: SessionPool, amqp: AmqpHelper
) -> Tuple[ScenarioResult, ScenarioResult]:
    """T6 & T7 (Fault Injection): Stop Node A while Node B operates, then restart Node A and recover."""
    _require_fault_permission(cfg, "T6")
    _require_fault_permission(cfg, "T7")
    rest_a = cfg.node_a_restaurants[0]
    rest_b = cfg.node_b_restaurants[0]

    # Pre-flight checks BEFORE stopping Node A (fail fast if AMQP credentials/port or cluster health are not ready)
    probe = GatherSeatHttpClient(cfg.web_base_url, timeout=5.0)
    web_before = probe.get_json("/api/health")
    assert web_before.status == 200 and web_before.body.get("data", {}).get("status") == "UP", (
        f"Java /api/health not UP before T6: {web_before.body}"
    )
    node_a_before = probe.get_json(cfg.node_a_health_url)
    node_b_before = probe.get_json(cfg.node_b_health_url)
    assert node_a_before.status == 200 and node_a_before.body.get("status") == "UP", (
        f"Node A not UP before T6: {node_a_before.body}"
    )
    assert node_b_before.status == 200 and node_b_before.body.get("status") == "UP", (
        f"Node B not UP before T6: {node_b_before.body}"
    )
    node_b_restarts_before = int(node_b_before.body.get("workers", {}).get("restarts_total", 0))
    pre_q_depth = amqp.queue_message_count(rest_a)
    assert pre_q_depth == 0, (
        f"Queue gatherseat.restaurant.{rest_a} already has {pre_q_depth} pending message(s) before T6; wait for drain first."
    )

    slot_a = db.create_isolated_slot([rest_a])
    slot_b = db.create_isolated_slot([rest_b])
    user_a, user_b = pool.ensure(2)

    node_a_stopped = False
    try:
        # ---- T6: Node A offline, Node B operational ----
        t6_start = time.perf_counter()
        a6: List[str] = []
        _run_remote_action(
            cfg,
            cfg.node_a_host,
            "systemctl stop gatherseat-worker && (systemctl is-active gatherseat-worker || true)",
            (
                f"Stop ONLY Erlang Node A (gatherseat-worker) on {cfg.node_a_host} — "
                "Node B, RabbitMQ, MySQL, and Tomcat stay running [wait for 'inactive' BEFORE pressing ENTER]"
            ),
        )
        node_a_stopped = True
        _wait_worker_offline(cfg.node_a_health_url, timeout_sec=15.0)
        a6.append(f"Confirmed Node A ({cfg.node_a_host}:8090) is offline while RabbitMQ, MySQL, Tomcat, and Node B stay running")

        # Confirm Node B still UP and booking on Node B succeeds!
        node_b_h = probe.get_json(cfg.node_b_health_url)
        assert node_b_h.status == 200 and node_b_h.body.get("status") == "UP", f"Node B not UP: {node_b_h.body}"
        res_b = user_b.book(rest_b, slot_b, guests=2)
        assert res_b.status == 201 and res_b.outcome == "CONFIRMED", f"Node B booking failed while Node A down: {res_b}"
        viol_b, metrics_b = db.check_slot_invariants(slot_b, rest_b)
        assert not viol_b and metrics_b["confirmed_reservations"] == 1 and metrics_b["table_allocations"] == 1
        a6.append(f"While Node A offline, Node B remained UP and confirmed booking on rest {rest_b} (DB confirmed=1, alloc=1)")

        # Send booking to Node A's restaurant -> expect 202 UNKNOWN (message queued durably in RabbitMQ)
        queued_token = f"rec-{uuid.uuid4().hex[:16]}"
        res_a_down = user_a.book(rest_a, slot_a, guests=2, request_id=queued_token)
        assert res_a_down.status == 202 and res_a_down.outcome == "UNKNOWN", (
            f"Expected HTTP 202 UNKNOWN while Node A down, got {res_a_down}"
        )
        q_depth = amqp.queue_message_count(rest_a)
        assert q_depth >= 1, f"Expected durable queued command in gatherseat.restaurant.{rest_a}, got {q_depth}"
        a6.append(
            f"Booking for offline Node A (rest {rest_a}) returned HTTP 202 UNKNOWN; queue depth={q_depth} (no silent loss; no cross-node failover claimed)"
        )

        res_t6 = ScenarioResult(
            test_id="T6",
            title="Node A Offline While Node B Remains Operational (Partitioned Isolation)",
            scope="fault-recovery",
            status="PASS",
            duration_sec=round(time.perf_counter() - t6_start, 2),
            summary=f"Node B served rest {rest_b} normally while Node A was stopped; rest {rest_a} returned 202 UNKNOWN and buffered durably.",
            details={"node_b_reservation_id": res_b.body["data"]["reservationId"], "queued_depth_rest_a": q_depth},
            assertions=a6,
        )

        # ---- T7: Restart Node A and verify durable queue drain + idempotent replay ----
        t7_start = time.perf_counter()
        a7: List[str] = []
        _run_remote_action(
            cfg,
            cfg.node_a_host,
            "systemctl start gatherseat-worker && systemctl is-active gatherseat-worker",
            f"Start Erlang Node A (gatherseat-worker) on {cfg.node_a_host} [wait for 'active' BEFORE pressing ENTER]",
        )
        node_a_stopped = False
        _wait_worker_health(cfg.node_a_health_url, lambda h: h.get("status") == "UP", timeout_sec=45.0)
        a7.append("Node A restarted and reported status=UP")

        # Wait for durable queue to drain
        deadline = time.monotonic() + 30.0
        while time.monotonic() < deadline and amqp.queue_message_count(rest_a) > 0:
            time.sleep(0.5)
        assert amqp.queue_message_count(rest_a) == 0, f"Queue gatherseat.restaurant.{rest_a} did not drain"
        a7.append(f"Queue gatherseat.restaurant.{rest_a} drained to 0 after Node A recovery")

        # Replay the EXACT same requestId -> must return stored CONFIRMED result with exactly 1 DB reservation
        replay = user_a.book(rest_a, slot_a, guests=2, request_id=queued_token)
        assert replay.status == 201 and replay.outcome == "CONFIRMED", f"Post-recovery replay failed: {replay}"
        rec_res_id = int(replay.body["data"]["reservationId"])
        viol_a, metrics_a = db.check_slot_invariants(slot_a, rest_a)
        rec_state = db.get_reservation_state(rec_res_id)
        assert metrics_a["confirmed_reservations"] == 1 and metrics_a["table_allocations"] == 1 and not viol_a
        assert rec_state is not None and rec_state["status"] == "CONFIRMED" and rec_state["allocation_count"] == 1

        # Confirm Node B remained untouched and Java /api/health returned to UP
        node_b_after = probe.get_json(cfg.node_b_health_url).body
        assert node_b_after.get("status") == "UP"
        assert int(node_b_after.get("workers", {}).get("restarts_total", 0)) == node_b_restarts_before
        web_after = probe.get_json("/api/health")
        assert web_after.status == 200 and web_after.body.get("data", {}).get("status") == "UP", (
            f"Java /api/health did not return to UP after T7: {web_after.body}"
        )
        a7.append(
            f"Replaying requestId '{queued_token}' after Node A restart returned stored CONFIRMED "
            f"reservationId={rec_res_id} (DB count=1, alloc=1, zero duplicates); Node B & Java /api/health UP"
        )

        res_t7 = ScenarioResult(
            test_id="T7",
            title="Node A Restart, Durable Queue Drain & Idempotent Recovery",
            scope="fault-recovery",
            status="PASS",
            duration_sec=round(time.perf_counter() - t7_start, 2),
            summary="Node A processed the buffered command on restart and idempotent replay returned the single stored reservation.",
            details={"recovered_reservation_id": rec_res_id, "db_metrics": metrics_a},
            assertions=a7,
        )
        return res_t6, res_t7
    finally:
        if node_a_stopped:
            try:
                _run_remote_action(
                    cfg,
                    cfg.node_a_host,
                    "systemctl start gatherseat-worker && systemctl is-active gatherseat-worker",
                    f"RESTORE Erlang Node A (gatherseat-worker) on {cfg.node_a_host} after test error [wait for 'active' BEFORE pressing ENTER]",
                )
                _wait_worker_health(cfg.node_a_health_url, lambda h: h.get("status") == "UP", timeout_sec=45.0)
                drain_deadline = time.monotonic() + 20.0
                while time.monotonic() < drain_deadline and amqp.queue_message_count(rest_a) > 0:
                    time.sleep(0.5)
            except Exception as restore_exc:
                print(
                    f"\nCRITICAL: Failed to auto-verify Node A restoration ({restore_exc}). "
                    f"Run `systemctl start gatherseat-worker` on {cfg.node_a_host} manually.",
                )


def run_t8_db_consistency_audit(db: DbInspector) -> ScenarioResult:
    """T8: Read-only global database persistence & consistency audit."""
    t0 = time.perf_counter()
    violations = db.audit_global_db_consistency()
    assert not violations, f"Global DB integrity violations found: {violations}"

    current_existing = db.snapshot_existing_counts() if not db.baseline_counts else {
        "existing_users": db.query(
            "SELECT COUNT(*) FROM app_user WHERE email NOT LIKE %s", (f"{db.email_prefix}%",)
        )[0][0],
        "existing_restaurants": db.query("SELECT COUNT(*) FROM restaurant")[0][0],
        "existing_tables": db.query("SELECT COUNT(*) FROM dining_table")[0][0],
        "existing_reservations": db.query(
            "SELECT COUNT(*) FROM reservation r JOIN app_user u ON u.id = r.customer_id "
            "WHERE u.email NOT LIKE %s",
            (f"{db.email_prefix}%",),
        )[0][0],
    }
    if db.baseline_counts:
        assert current_existing == db.baseline_counts, (
            f"Pre-existing university DB counts changed! before={db.baseline_counts} after={current_existing}"
        )

    return ScenarioResult(
        test_id="T8",
        title="Database Persistence & Global Consistency Audit",
        scope="db-audit",
        status="PASS",
        duration_sec=round(time.perf_counter() - t0, 2),
        summary="Zero duplicate allocations, zero member conflicts, zero orphaned holds, and pre-existing data intact.",
        details={"existing_record_counts": current_existing},
        assertions=[
            "0 duplicate (table_id, slot_id) allocations",
            "0 duplicate (customer_id, slot_id) active CONFIRMED reservations",
            "1:1 consistency between CONFIRMED reservations and table_allocation",
            "0 allocations referencing closed groups or closed waitlist offers",
            "0 over-capacity reservations",
            f"Pre-existing university records unchanged: {current_existing}",
        ],
    )


def run_t9_rabbitmq_disconnect_reconnect(
    cfg: ClusterConfig, db: DbInspector, pool: SessionPool, amqp: Optional[AmqpHelper] = None
) -> ScenarioResult:
    """T9 (Fault Injection): Stop & restart RabbitMQ on Server 1 and verify clean 503 outage + auto-reconnect."""
    _require_fault_permission(cfg, "T9")
    t0 = time.perf_counter()
    assertions: List[str] = []
    rest_a = cfg.node_a_restaurants[0]
    rest_b = cfg.node_b_restaurants[0]
    rmq_host = cfg.amqp_tunnel_origin.split(":")[0] if (cfg.amqp_ssh_tunnel and cfg.amqp_tunnel_origin) else cfg.amqp_host

    # Pre-flight checks BEFORE stopping RabbitMQ (fail fast if cluster/AMQP is not clean)
    probe = GatherSeatHttpClient(cfg.web_base_url, timeout=5.0)
    web_before = probe.get_json("/api/health")
    assert web_before.status == 200 and web_before.body.get("data", {}).get("status") == "UP", (
        f"Java /api/health not UP before T9: {web_before.body}"
    )
    node_a_before = probe.get_json(cfg.node_a_health_url)
    node_b_before = probe.get_json(cfg.node_b_health_url)
    assert node_a_before.status == 200 and node_a_before.body.get("status") == "UP", (
        f"Node A not UP before T9: {node_a_before.body}"
    )
    assert node_b_before.status == 200 and node_b_before.body.get("status") == "UP", (
        f"Node B not UP before T9: {node_b_before.body}"
    )
    assert node_a_before.body.get("outbox", {}).get("ready") is True, f"Node A outbox not ready before T9: {node_a_before.body}"
    assert node_b_before.body.get("outbox", {}).get("ready") is True, f"Node B outbox not ready before T9: {node_b_before.body}"
    if amqp is not None:
        qa_pre = amqp.queue_message_count(rest_a)
        qb_pre = amqp.queue_message_count(rest_b)
        assert qa_pre == 0 and qb_pre == 0, (
            f"Pending messages exist in RabbitMQ before T9 (rest {rest_a}={qa_pre}, rest {rest_b}={qb_pre}); wait for drain first."
        )
        assertions.append(
            f"Pre-flight passed: Java, Node A, Node B (consumers + outbox) UP; queues rest {rest_a}=0 and rest {rest_b}=0"
        )
    else:
        assertions.append("Pre-flight passed: Java, Node A, and Node B (consumers + outbox) UP")

    slot_down = db.create_isolated_slot([rest_a])
    slot_a = db.create_isolated_slot([rest_a])
    slot_b = db.create_isolated_slot([rest_b])
    user_a, user_b = pool.ensure(2)

    def _amqp_disconnected(h: Dict[str, Any]) -> bool:
        details = h.get("workers", {}).get("details", [])
        return h.get("status") != "UP" or any(d.get("amqp_connected") is False for d in details)

    def _amqp_fully_recovered(h: Dict[str, Any]) -> bool:
        details = h.get("workers", {}).get("details", [])
        return (
            h.get("status") == "UP"
            and h.get("outbox", {}).get("ready") is True
            and bool(details)
            and all(d.get("amqp_connected") is True and d.get("consuming") is True for d in details)
        )

    rmq_stopped = False
    try:
        _run_remote_action(
            cfg,
            rmq_host,
            "systemctl stop rabbitmq-server && (systemctl is-active rabbitmq-server || true)",
            (
                f"Stop ONLY RabbitMQ (rabbitmq-server) on Server 1 ({rmq_host}) — "
                "MySQL, Tomcat, Node A, and Node B stay running [wait for 'inactive' BEFORE pressing ENTER]"
            ),
        )
        rmq_stopped = True

        # Confirm both Erlang nodes actually observed AMQP disconnect before firing outage request
        _wait_worker_health(cfg.node_a_health_url, _amqp_disconnected, timeout_sec=20.0)
        _wait_worker_health(cfg.node_b_health_url, _amqp_disconnected, timeout_sec=20.0)
        assertions.append("Confirmed both Erlang Node A and Node B detected RabbitMQ disconnect (amqp_connected=false)")

        down_reply = user_a.book(rest_a, slot_down, guests=2)
        assert down_reply.status == 503, f"Expected HTTP 503 during RabbitMQ outage, got {down_reply}"
        viol_d, metrics_d = db.check_slot_invariants(slot_down, rest_a)
        assert metrics_d["confirmed_reservations"] == 0 and metrics_d["table_allocations"] == 0 and not viol_d
        assertions.append("During RabbitMQ outage, HTTP POST /api/bookings returned 503 with 0 partial DB rows")

        _run_remote_action(
            cfg,
            rmq_host,
            "systemctl start rabbitmq-server && systemctl is-active rabbitmq-server",
            f"Start RabbitMQ (rabbitmq-server) on Server 1 ({rmq_host}) [wait for 'active' BEFORE pressing ENTER]",
        )
        rmq_stopped = False

        _wait_worker_health(cfg.node_a_health_url, _amqp_fully_recovered, timeout_sec=60.0)
        _wait_worker_health(cfg.node_b_health_url, _amqp_fully_recovered, timeout_sec=60.0)
        web_after = probe.get_json("/api/health")
        assert web_after.status == 200 and web_after.body.get("data", {}).get("status") == "UP", (
            f"Java /api/health did not return to UP after RabbitMQ restart: {web_after.body}"
        )
        assertions.append("Both Erlang Node A and Node B (all consumers + outbox) and Java /api/health recovered to UP")

        # Confirm the failed 503 request during outage was NEVER silently queued or booked after restart
        viol_d_post, metrics_d_post = db.check_slot_invariants(slot_down, rest_a)
        assert metrics_d_post["confirmed_reservations"] == 0 and metrics_d_post["table_allocations"] == 0 and not viol_d_post

        # Verify fresh end-to-end bookings & cancellations on BOTH Node A and Node B after recovery
        ra = user_a.book(rest_a, slot_a, guests=2)
        rb = user_b.book(rest_b, slot_b, guests=2)
        assert ra.status == 201 and ra.outcome == "CONFIRMED", f"Post-RMQ-restart Node A book failed: {ra}"
        assert rb.status == 201 and rb.outcome == "CONFIRMED", f"Post-RMQ-restart Node B book failed: {rb}"
        res_a_id = int(ra.body["data"]["reservationId"])
        res_b_id = int(rb.body["data"]["reservationId"])

        viol_a, metrics_a = db.check_slot_invariants(slot_a, rest_a)
        viol_b, metrics_b = db.check_slot_invariants(slot_b, rest_b)
        state_a = db.get_reservation_state(res_a_id)
        state_b = db.get_reservation_state(res_b_id)
        assert not viol_a and metrics_a["confirmed_reservations"] == 1 and metrics_a["table_allocations"] == 1
        assert not viol_b and metrics_b["confirmed_reservations"] == 1 and metrics_b["table_allocations"] == 1
        assert state_a is not None and state_a["status"] == "CONFIRMED" and state_a["allocation_count"] == 1
        assert state_b is not None and state_b["status"] == "CONFIRMED" and state_b["allocation_count"] == 1

        ca = user_a.cancel_booking(res_a_id)
        cb = user_b.cancel_booking(res_b_id)
        assert ca.status == 200 and ca.outcome == "CANCELLED", f"Post-RMQ-restart Node A cancel failed: {ca}"
        assert cb.status == 200 and cb.outcome == "CANCELLED", f"Post-RMQ-restart Node B cancel failed: {cb}"
        assert db.get_reservation_state(res_a_id)["allocation_count"] == 0
        assert db.get_reservation_state(res_b_id)["allocation_count"] == 0

        if amqp is not None:
            qa_post = amqp.queue_message_count(rest_a)
            qb_post = amqp.queue_message_count(rest_b)
            assert qa_post == 0 and qb_post == 0, (
                f"Unexpected pending messages after T9 recovery (rest {rest_a}={qa_post}, rest {rest_b}={qb_post})"
            )

        assertions.append(
            f"Java CommandPublisher reconnected and verified fresh book+cancel on Node A (rest {rest_a}, res {res_a_id}) "
            f"& Node B (rest {rest_b}, res {res_b_id}); outage slot remained empty (0 rows)"
        )

        return ScenarioResult(
            test_id="T9",
            title="RabbitMQ Disconnect, Auto-Reconnect & Command Recovery",
            scope="fault-recovery",
            status="PASS",
            duration_sec=round(time.perf_counter() - t0, 2),
            summary="Verified clean HTTP 503 during RabbitMQ outage and automatic reconnection of Java + Erlang A/B.",
            details={"node_a_post_res": res_a_id, "node_b_post_res": res_b_id},
            assertions=assertions,
        )
    finally:
        if rmq_stopped:
            try:
                _run_remote_action(
                    cfg,
                    rmq_host,
                    "systemctl start rabbitmq-server && systemctl is-active rabbitmq-server",
                    f"RESTORE RabbitMQ (rabbitmq-server) on Server 1 ({rmq_host}) after test error [wait for 'active' BEFORE pressing ENTER]",
                )
                _wait_worker_health(cfg.node_a_health_url, _amqp_fully_recovered, timeout_sec=60.0)
                _wait_worker_health(cfg.node_b_health_url, _amqp_fully_recovered, timeout_sec=60.0)
            except Exception as restore_exc:
                print(
                    f"\nCRITICAL: Failed to verify RabbitMQ restoration ({restore_exc}). "
                    f"Run `systemctl start rabbitmq-server` on {rmq_host} manually.",
                )


def run_t10a_group_bookings(
    cfg: ClusterConfig, db: DbInspector, pool: SessionPool
) -> ScenarioResult:
    """T10A: Full HTTP group booking lifecycle on Node A & Node B (hold, contention, auto-confirm, cancel, decline, outbox)."""
    t0 = time.perf_counter()
    assertions: List[str] = []
    rest_a = cfg.node_a_restaurants[0]
    rest_b = cfg.node_b_restaurants[0]
    tables_a = [t for t in db.get_tables(rest_a) if t[2] >= 3]
    tables_b = [t for t in db.get_tables(rest_b) if t[2] >= 3]
    assert tables_a and tables_b, f"Restaurants {rest_a} and {rest_b} must each have a table with capacity >= 3"
    table_a = tables_a[0][0]
    table_b = tables_b[0][0]

    n_comp = max(2, cfg.group_competitors)
    users = pool.ensure(3 + n_comp)
    org, inv1, inv2 = users[0], users[1], users[2]
    competitors = users[3 : 3 + n_comp]

    # --- Node A: create hold -> block ordinary bookings -> concurrent accept auto-confirm -> shared visibility -> cancel -> outbox ---
    slot_ga = db.create_isolated_slot([rest_a])
    g_create = org.create_group(rest_a, slot_ga, [inv1.email, inv2.email], table_id=table_a)
    assert g_create.status == 201 and g_create.outcome == "GROUP_CREATED", f"Node A group create failed: {g_create}"
    group_a_id = int(g_create.body["data"]["groupId"])

    g_pending = db.get_group_state(group_a_id)
    assert g_pending is not None and g_pending["status"] == "PENDING", f"Node A group not PENDING: {g_pending}"
    assert g_pending["deadline_in_future"] is True, f"Node A group deadline not in future: {g_pending}"
    assert g_pending["group_allocation_count"] == 1 and g_pending["reservation_id"] is None, (
        f"Node A group hold allocation invalid: {g_pending}"
    )
    assert g_pending["member_counts"].get("ACCEPTED") == 1 and g_pending["member_counts"].get("INVITED") == 2, (
        f"Node A group member counts unexpected: {g_pending}"
    )

    barrier_steal = threading.Barrier(len(competitors))

    def try_steal(cli: GatherSeatHttpClient) -> HttpApiReply:
        barrier_steal.wait(timeout=20)
        return cli.book(rest_a, slot_ga, guests=2, table_id=table_a)

    with ThreadPoolExecutor(max_workers=len(competitors)) as ex:
        steal_replies = list(ex.map(try_steal, competitors))
    assert all(r.status == 409 and r.outcome in ("TABLE_TAKEN", "NO_TABLE", "CONFLICT") for r in steal_replies), (
        f"Node A group hold failed to block ordinary bookings: {[(r.status, r.outcome) for r in steal_replies]}"
    )
    assertions.append(
        f"10A (Node A, rest {rest_a}): group {group_a_id} PENDING (deadline>now, alloc=1) blocked {len(competitors)} concurrent ordinary bookings"
    )

    barrier_acc = threading.Barrier(2)

    def do_accept(cli: GatherSeatHttpClient) -> HttpApiReply:
        barrier_acc.wait(timeout=20)
        return cli.respond_group(group_a_id, "accept")

    with ThreadPoolExecutor(max_workers=2) as ex:
        f1 = ex.submit(do_accept, inv1)
        f2 = ex.submit(do_accept, inv2)
        acc1, acc2 = f1.result(), f2.result()

    assert acc1.status == 200 and acc2.status == 200, f"Node A concurrent accept HTTP error: {(acc1.status, acc2.status)}"
    outcomes_acc = {acc1.outcome, acc2.outcome}
    assert outcomes_acc == {"RESPONDED", "GROUP_CONFIRMED"}, f"Unexpected concurrent accept outcomes: {outcomes_acc}"

    grp_http = org.get_group(group_a_id)
    assert grp_http.status == 200, f"GET /api/groups/{group_a_id} failed: {grp_http}"
    grp_state = grp_http.body["data"]
    res_a_id = int(grp_state["reservationId"])
    assert grp_state["status"] == "CONFIRMED"

    g_conf = db.get_group_state(group_a_id)
    r_conf = db.get_reservation_state(res_a_id)
    viol_a, metrics_a = db.check_slot_invariants(slot_ga, rest_a, expected_single_table_id=table_a)
    assert g_conf is not None and g_conf["status"] == "CONFIRMED" and g_conf["group_allocation_count"] == 0, (
        f"Node A confirmed group state invalid: {g_conf}"
    )
    assert r_conf is not None and r_conf["status"] == "CONFIRMED" and r_conf["allocation_count"] == 1, (
        f"Node A confirmed group reservation state invalid: {r_conf}"
    )
    assert not viol_a and metrics_a["confirmed_reservations"] == 1 and metrics_a["table_allocations"] == 1, (
        f"Node A confirmed group invariants failed: viol={viol_a}, metrics={metrics_a}"
    )

    inv1_bookings_rep = inv1.my_bookings()
    assert inv1_bookings_rep.status == 200
    shared_matches = [b for b in inv1_bookings_rep.body.get("data", []) if b["id"] == res_a_id]
    assert len(shared_matches) == 1 and shared_matches[0]["shared"] is True and shared_matches[0]["canCancel"] is False
    unauth_cancel = inv1.cancel_booking(res_a_id)
    assert unauth_cancel.status == 404, f"Invited member cancel should return 404, got {unauth_cancel}"

    # Organizer cancels confirmed group reservation -> releases table & cancels group
    org_cancel = org.cancel_booking(res_a_id)
    assert org_cancel.status == 200 and org_cancel.outcome == "CANCELLED", f"Organizer cancel failed: {org_cancel}"
    r_after = db.get_reservation_state(res_a_id)
    g_after = db.get_group_state(group_a_id)
    viol_a_after, metrics_a_after = db.check_slot_invariants(slot_ga, rest_a)
    assert r_after is not None and r_after["status"] == "CANCELLED" and r_after["allocation_count"] == 0
    assert g_after is not None and g_after["status"] == "CANCELLED" and g_after["group_allocation_count"] == 0
    assert not viol_a_after and metrics_a_after["confirmed_reservations"] == 0 and metrics_a_after["table_allocations"] == 0

    outbox_a = db.wait_for_outbox_published(group_a_id, min_events=2, timeout_sec=15.0)
    assertions.append(
        f"10A (Node A, rest {rest_a}): concurrent accept -> CONFIRMED (res {res_a_id}), shared visibility & 404 non-owner cancel, "
        f"organizer cancel -> CANCELLED (alloc=0), outbox drained ({outbox_a['total']} published, 0 pending)"
    )

    # --- Node B: pending group hold + organizer cancel + invitee decline + outbox verification ---
    slot_gb = db.create_isolated_slot([rest_b])
    gb_create = org.create_group(rest_b, slot_gb, [inv1.email, inv2.email], table_id=table_b)
    assert gb_create.status == 201 and gb_create.outcome == "GROUP_CREATED", f"Node B group create failed: {gb_create}"
    group_b_id = int(gb_create.body["data"]["groupId"])

    gb_pending = db.get_group_state(group_b_id)
    assert gb_pending is not None and gb_pending["status"] == "PENDING" and gb_pending["deadline_in_future"] is True
    assert gb_pending["group_allocation_count"] == 1
    comp_b = competitors[0].book(rest_b, slot_gb, guests=2, table_id=table_b)
    assert comp_b.status == 409 and comp_b.outcome in ("TABLE_TAKEN", "NO_TABLE", "CONFLICT"), (
        f"Node B pending hold did not block ordinary booking: {comp_b}"
    )
    gb_cancel = org.cancel_group(group_b_id)
    assert gb_cancel.status == 200 and gb_cancel.outcome == "GROUP_CANCELLED", f"Node B pending cancel failed: {gb_cancel}"
    gb_after = db.get_group_state(group_b_id)
    viol_b_after, metrics_b_after = db.check_slot_invariants(slot_gb, rest_b)
    assert gb_after is not None and gb_after["status"] == "CANCELLED" and gb_after["group_allocation_count"] == 0
    assert not viol_b_after and metrics_b_after["table_allocations"] == 0
    outbox_b = db.wait_for_outbox_published(group_b_id, min_events=2, timeout_sec=15.0)
    assertions.append(
        f"10A (Node B, rest {rest_b}): group {group_b_id} PENDING hold blocked ordinary booking -> "
        f"organizer cancel -> GROUP_CANCELLED (alloc=0), outbox drained ({outbox_b['total']} published, 0 pending)"
    )

    # Node B invitee decline releases pending hold immediately
    slot_gd = db.create_isolated_slot([rest_b])
    gd_create = org.create_group(rest_b, slot_gd, [inv1.email, inv2.email], table_id=table_b)
    assert gd_create.status == 201 and gd_create.outcome == "GROUP_CREATED", f"Node B decline-group create failed: {gd_create}"
    group_d_id = int(gd_create.body["data"]["groupId"])
    gd_decline = inv1.respond_group(group_d_id, "decline")
    assert gd_decline.status == 200 and gd_decline.outcome == "RESPONDED", f"Node B invitee decline failed: {gd_decline}"
    gd_after = db.get_group_state(group_d_id)
    assert gd_after is not None and gd_after["status"] == "CANCELLED" and gd_after["group_allocation_count"] == 0
    assert gd_after["member_counts"].get("DECLINED") == 1
    outbox_d = db.wait_for_outbox_published(group_d_id, min_events=2, timeout_sec=15.0)
    assertions.append(
        f"10A (Node B, rest {rest_b}): invitee decline on group {group_d_id} -> CANCELLED (alloc=0), "
        f"outbox drained ({outbox_d['total']} published, 0 pending)"
    )

    return ScenarioResult(
        test_id="T10A",
        title="Group Booking Lifecycle & Outbox Verification (HTTP E2E, Node A & Node B)",
        scope="full-distributed-e2e",
        status="PASS",
        duration_sec=round(time.perf_counter() - t0, 2),
        summary=f"Verified group holds, contention, concurrent auto-confirm, cancel, decline, and outbox drain on Node A (rest {rest_a}) & Node B (rest {rest_b}).",
        details={
            "node_a_group_id": group_a_id,
            "node_a_reservation_id": res_a_id,
            "node_a_outbox": outbox_a,
            "node_b_cancelled_group_id": group_b_id,
            "node_b_declined_group_id": group_d_id,
            "node_b_outbox_cancel": outbox_b,
            "node_b_outbox_decline": outbox_d,
        },
        assertions=assertions,
    )


def run_t10b_waitlist_concurrency(
    cfg: ClusterConfig, db: DbInspector, pool: SessionPool, amqp: AmqpHelper
) -> ScenarioResult:
    """T10B: Waitlist enrollment, atomic table-release FIFO offers, cascade/expiry, acceptance & leave on Node A & Node B."""
    t0 = time.perf_counter()
    assertions: List[str] = []
    rest_a = cfg.node_a_restaurants[0]
    rest_b = cfg.node_b_restaurants[0]

    # Pick a single-fitting-table restaurant on Node A if available (restaurant 2 = London [4]), else rest_a
    cand_2 = [t for t in db.get_tables(2) if t[2] >= 2] if 2 in cfg.node_a_restaurants else []
    wl_rest_a = 2 if len(cand_2) == 1 else rest_a
    wl_tables_a = [t for t in db.get_tables(wl_rest_a) if t[2] >= 2]
    wl_tables_b = [t for t in db.get_tables(rest_b) if t[2] >= 2]
    assert wl_tables_a and wl_tables_b, "Waitlist restaurants must have tables with capacity >= 2"

    # Need enough isolated users to fill all fitting tables + 3 waiters + 1 ordinary competitor
    needed_users = max(len(wl_tables_a) + 4, len(wl_tables_b) + 2)
    wl_users = pool.ensure(needed_users)

    # --- Node A waitlist FIFO cascade, exclusive hold blocking, accept & leave ---
    slot_wa = db.create_isolated_slot([wl_rest_a])
    fill_res_a: List[Tuple[GatherSeatHttpClient, int, int]] = []
    for idx, (tid, _tnum, _cap) in enumerate(wl_tables_a):
        b = wl_users[idx].book(wl_rest_a, slot_wa, guests=2, table_id=tid)
        assert b.status == 201 and b.outcome == "CONFIRMED", f"Node A waitlist fill book failed: {b}"
        fill_res_a.append((wl_users[idx], int(b.body["data"]["reservationId"]), tid))

    waiters_a = wl_users[len(wl_tables_a) : len(wl_tables_a) + 3]
    competitor_a = wl_users[len(wl_tables_a) + 3]
    waiter_ids_a = [db.lookup_user_id(w.email) for w in waiters_a]

    entry_ids_a: List[int] = []
    for uid in waiter_ids_a:
        rep = amqp.rpc(
            wl_rest_a,
            {
                "request_id": f"wl-a-join-{uuid.uuid4().hex[:14]}",
                "operation": "waitlist_join",
                "actor_id": uid,
                "restaurant_id": wl_rest_a,
                "slot_id": slot_wa,
                "guests": 2,
            },
        )
        assert rep.get("code") == "WAITLIST_JOINED", f"Node A waitlist_join failed: {rep}"
        entry_ids_a.append(int(rep["entry_id"]))
        time.sleep(0.02)

    # HTTP cancel of first filled table -> atomic FIFO offer to Waiter 0
    filler_cli_a, filler_res_a, offered_table_a = fill_res_a[0]
    c_rep_a = filler_cli_a.cancel_booking(filler_res_a)
    assert c_rep_a.status == 200 and c_rep_a.outcome == "CANCELLED", f"Node A fill cancel failed: {c_rep_a}"

    [(offer_0,)] = db.query("SELECT id FROM waitlist_offer WHERE entry_id = %s AND status = 'OFFERED'", (entry_ids_a[0],))
    offer_0 = int(offer_0)
    o0_state = db.get_waitlist_offer_state(offer_0)
    assert o0_state is not None and o0_state["status"] == "OFFERED" and o0_state["entry_status"] == "OFFERED"
    assert o0_state["deadline_in_future"] is True and o0_state["offer_allocation_count"] == 1

    # Exclusive waitlist offer blocks competing ordinary HTTP booking on the offered table
    steal_wl = competitor_a.book(wl_rest_a, slot_wa, guests=2, table_id=offered_table_a)
    assert steal_wl.status == 409 and steal_wl.outcome in ("TABLE_TAKEN", "NO_TABLE", "CONFLICT"), (
        f"Active waitlist offer failed to block ordinary HTTP booking: {steal_wl}"
    )

    if cfg.allow_deadline_backdate:
        # Opt-in sweeper-expiry path (requires MySQL UPDATE privilege; NOT used with gatherseat_test)
        db.execute("UPDATE waitlist_offer SET deadline_at = NOW(6) - INTERVAL 1 SECOND WHERE id = %s", (offer_0,))
        deadline = time.monotonic() + 25.0
        offer_1 = None
        while time.monotonic() < deadline:
            rows = db.query("SELECT id FROM waitlist_offer WHERE entry_id = %s AND status = 'OFFERED'", (entry_ids_a[1],))
            if rows:
                offer_1 = int(rows[0][0])
                break
            time.sleep(0.3)
        assert offer_1 is not None, "Erlang gw_waitlist_recovery sweeper did not promote next FIFO waiter"
        o0_after = db.get_waitlist_offer_state(offer_0)
        assert o0_after is not None and o0_after["status"] == "EXPIRED" and o0_after["entry_status"] == "EXPIRED"
        cascade_mode = "sweeper-expiry-backdate"
    else:
        # Safe SELECT/INSERT/DELETE path (compatible with gatherseat_test): decline triggers atomic FIFO cascade to Waiter 1
        dec_wl = amqp.rpc(
            wl_rest_a,
            {
                "request_id": f"wl-a-dec-{uuid.uuid4().hex[:14]}",
                "operation": "waitlist_respond",
                "actor_id": waiter_ids_a[0],
                "restaurant_id": wl_rest_a,
                "offer_id": offer_0,
                "response": "decline",
            },
        )
        assert dec_wl.get("code") == "OFFER_DECLINED", f"Node A waitlist_respond decline failed: {dec_wl}"
        o0_after = db.get_waitlist_offer_state(offer_0)
        assert o0_after is not None and o0_after["status"] == "DECLINED" and o0_after["entry_status"] == "CANCELLED"
        assert o0_after["offer_allocation_count"] == 0
        [(offer_1,)] = db.query("SELECT id FROM waitlist_offer WHERE entry_id = %s AND status = 'OFFERED'", (entry_ids_a[1],))
        offer_1 = int(offer_1)
        cascade_mode = "decline-fifo-cascade (no UPDATE privilege required; offer deadline_at>NOW verified)"

    o1_state = db.get_waitlist_offer_state(offer_1)
    assert o1_state is not None and o1_state["status"] == "OFFERED" and o1_state["offer_allocation_count"] == 1

    # Waiter 1 accepts via AMQP -> atomic reservation conversion
    acc_wl_a = amqp.rpc(
        wl_rest_a,
        {
            "request_id": f"wl-a-acc-{uuid.uuid4().hex[:14]}",
            "operation": "waitlist_respond",
            "actor_id": waiter_ids_a[1],
            "restaurant_id": wl_rest_a,
            "offer_id": offer_1,
            "response": "accept",
        },
    )
    assert acc_wl_a.get("code") == "OFFER_ACCEPTED", f"Node A waitlist_respond accept failed: {acc_wl_a}"
    res_wl_a = int(acc_wl_a["reservation_id"])
    o1_after = db.get_waitlist_offer_state(offer_1)
    r_wl_a = db.get_reservation_state(res_wl_a)
    viol_wa, _ = db.check_slot_invariants(slot_wa, wl_rest_a)
    assert o1_after is not None and o1_after["status"] == "ACCEPTED" and o1_after["offer_allocation_count"] == 0
    assert r_wl_a is not None and r_wl_a["status"] == "CONFIRMED" and r_wl_a["allocation_count"] == 1
    assert not viol_wa, f"Node A waitlist slot invariants violated: {viol_wa}"

    # Waiter 2 leaves cleanly via AMQP waitlist_leave
    leave_wl = amqp.rpc(
        wl_rest_a,
        {
            "request_id": f"wl-a-lv-{uuid.uuid4().hex[:14]}",
            "operation": "waitlist_leave",
            "actor_id": waiter_ids_a[2],
            "restaurant_id": wl_rest_a,
            "entry_id": entry_ids_a[2],
        },
    )
    assert leave_wl.get("code") == "WAITLIST_LEFT", f"Node A waitlist_leave failed: {leave_wl}"
    [(e2_status,)] = db.query("SELECT status FROM waitlist_entry WHERE id = %s", (entry_ids_a[2],))
    assert str(e2_status) == "CANCELLED", f"Waiter 2 entry not CANCELLED after waitlist_leave: {e2_status}"
    assertions.append(
        f"10B (Node A, rest {wl_rest_a}): FIFO join (3 waiters) -> HTTP cancel offered waiter 0 (offer {offer_0}, blocked ordinary book) -> "
        f"{cascade_mode} -> waiter 1 OFFER_ACCEPTED (res {res_wl_a}, alloc=1) -> waiter 2 WAITLIST_LEFT, 0 violations"
    )

    # --- Node B waitlist promotion & acceptance verification ---
    slot_wb = db.create_isolated_slot([rest_b])
    fill_res_b: List[Tuple[GatherSeatHttpClient, int]] = []
    for idx, (tid, _tnum, _cap) in enumerate(wl_tables_b):
        b = wl_users[idx].book(rest_b, slot_wb, guests=2, table_id=tid)
        assert b.status == 201 and b.outcome == "CONFIRMED", f"Node B waitlist fill book failed: {b}"
        fill_res_b.append((wl_users[idx], int(b.body["data"]["reservationId"])))

    waiter_b = wl_users[len(wl_tables_b)]
    waiter_b_id = db.lookup_user_id(waiter_b.email)
    join_b = amqp.rpc(
        rest_b,
        {
            "request_id": f"wl-b-join-{uuid.uuid4().hex[:14]}",
            "operation": "waitlist_join",
            "actor_id": waiter_b_id,
            "restaurant_id": rest_b,
            "slot_id": slot_wb,
            "guests": 2,
        },
    )
    assert join_b.get("code") == "WAITLIST_JOINED", f"Node B waitlist_join failed: {join_b}"
    entry_b_id = int(join_b["entry_id"])

    filler_cli_b, filler_res_b = fill_res_b[0]
    c_rep_b = filler_cli_b.cancel_booking(filler_res_b)
    assert c_rep_b.status == 200 and c_rep_b.outcome == "CANCELLED", f"Node B fill cancel failed: {c_rep_b}"

    [(offer_b,)] = db.query("SELECT id FROM waitlist_offer WHERE entry_id = %s AND status = 'OFFERED'", (entry_b_id,))
    offer_b = int(offer_b)
    ob_state = db.get_waitlist_offer_state(offer_b)
    assert ob_state is not None and ob_state["status"] == "OFFERED" and ob_state["deadline_in_future"] is True
    assert ob_state["offer_allocation_count"] == 1

    acc_wl_b = amqp.rpc(
        rest_b,
        {
            "request_id": f"wl-b-acc-{uuid.uuid4().hex[:14]}",
            "operation": "waitlist_respond",
            "actor_id": waiter_b_id,
            "restaurant_id": rest_b,
            "offer_id": offer_b,
            "response": "accept",
        },
    )
    assert acc_wl_b.get("code") == "OFFER_ACCEPTED", f"Node B waitlist_respond accept failed: {acc_wl_b}"
    res_wl_b = int(acc_wl_b["reservation_id"])
    r_wl_b = db.get_reservation_state(res_wl_b)
    viol_wb, _ = db.check_slot_invariants(slot_wb, rest_b)
    assert r_wl_b is not None and r_wl_b["status"] == "CONFIRMED" and r_wl_b["allocation_count"] == 1
    assert not viol_wb, f"Node B waitlist slot invariants violated: {viol_wb}"
    assertions.append(
        f"10B (Node B, rest {rest_b}): waitlist_join -> HTTP cancel promoted offer {offer_b} -> "
        f"OFFER_ACCEPTED (res {res_wl_b}, alloc=1), 0 violations"
    )

    return ScenarioResult(
        test_id="T10B",
        title="Waiting-List Enrollment, Atomic Promotion & Acceptance (Broker->Erlang->DB, Node A & Node B)",
        scope="broker-erlang-db",
        status="PASS",
        duration_sec=round(time.perf_counter() - t0, 2),
        summary=f"Verified FIFO waitlist promotion, exclusive offer blocking, cascade ({cascade_mode}), acceptance, and leave on Node A (rest {wl_rest_a}) & Node B (rest {rest_b}).",
        details={
            "node_a_restaurant": wl_rest_a,
            "node_a_waitlist_reservation_id": res_wl_a,
            "node_b_restaurant": rest_b,
            "node_b_waitlist_reservation_id": res_wl_b,
            "cascade_mode": cascade_mode,
        },
        assertions=assertions,
    )


def run_t10_group_and_waitlist_concurrency(
    cfg: ClusterConfig, db: DbInspector, pool: SessionPool, amqp: AmqpHelper
) -> ScenarioResult:
    """T10: Combined Group Booking (HTTP E2E) & Waiting-List (Broker->Erlang->DB) on Node A & Node B."""
    t0 = time.perf_counter()
    res_a = run_t10a_group_bookings(cfg, db, pool)
    res_b = run_t10b_waitlist_concurrency(cfg, db, pool, amqp)
    return ScenarioResult(
        test_id="T10",
        title="Group Booking (HTTP E2E) & Waiting-List Promotion (Broker->Erlang->DB) on Node A & Node B",
        scope="full-distributed-e2e",
        status="PASS",
        duration_sec=round(time.perf_counter() - t0, 2),
        summary="Verified dual-node group holds/auto-confirm/cancel/decline/outbox and FIFO waitlist promotion/cascade/accept.",
        details={"group": res_a.details, "waitlist": res_b.details},
        assertions=res_a.assertions + res_b.assertions,
    )
