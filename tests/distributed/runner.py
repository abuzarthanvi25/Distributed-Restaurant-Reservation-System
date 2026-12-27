"""CLI runner and professor-ready Markdown/JSON report generator for GatherSeat distributed tests.

Requires explicit environment selection (`--profile local` or `--profile university`) so tests
never accidentally connect to the wrong database or broker.

Local Docker dry-run:
    python -m tests.distributed.runner --profile local --suite safe --dry-run

University 5-server dry-run (starts safely with 2 concurrent requests):
    python -m tests.distributed.runner --profile university --suite safe --dry-run

University larger stress tiers (requires explicit --allow-large-stress):
    python -m tests.distributed.runner --profile university --tests T3 --tiers 10,25,50,100 --allow-large-stress

University fault-injection demo (requires explicit --allow-fault-injection):
    python -m tests.distributed.runner --profile university --suite fault --allow-fault-injection --manual-faults
"""

import argparse
from datetime import datetime, timezone
import json
from pathlib import Path
import sys
import time
from typing import Any, Dict, List
import uuid

from tests.distributed.client import AmqpHelper, DbInspector
from tests.distributed.config import ClusterConfig
from tests.distributed.scenarios import (
    ALL_TEST_IDS,
    EXPLICIT_SUBTEST_IDS,
    FAULT_TEST_IDS,
    READONLY_TEST_IDS,
    SAFE_TEST_IDS,
    ScenarioResult,
    SessionPool,
    run_t1_e2e_dual_node,
    run_t2_concurrent_table_and_cross_node,
    run_t3_stress_10_25_50_100,
    run_t4_idempotency,
    run_t5_erlang_consumer_crash,
    run_t6_t7_node_offline_and_recovery,
    run_t8_db_consistency_audit,
    run_t9_rabbitmq_disconnect_reconnect,
    run_t10a_group_bookings,
    run_t10b_waitlist_concurrency,
    run_t10_group_and_waitlist_concurrency,
)


def select_tests(suite: str, explicit_tests: str) -> List[str]:
    if explicit_tests:
        valid = set(ALL_TEST_IDS) | set(EXPLICIT_SUBTEST_IDS)
        chosen = [t.strip().upper() for t in explicit_tests.split(",") if t.strip()]
        unknown = [t for t in chosen if t not in valid]
        if unknown:
            raise ValueError(f"Unknown test IDs: {unknown}. Valid IDs: {ALL_TEST_IDS + sorted(EXPLICIT_SUBTEST_IDS)}")
        return chosen
    if suite == "safe":
        return list(SAFE_TEST_IDS)
    if suite == "fault":
        return ["T5", "T6", "T7", "T8", "T9"]
    if suite == "all":
        return list(ALL_TEST_IDS)
    raise ValueError(f"Unknown suite: {suite}")


def _format_cleanup_line(cleanup_summary: Dict[str, Any]) -> str:
    status = cleanup_summary.get("status", "UNKNOWN")
    verified = bool(cleanup_summary.get("verified", False))
    att_u = cleanup_summary.get("attempted_users", cleanup_summary.get("cleaned_users", 0))
    del_u = cleanup_summary.get("deleted_users", cleanup_summary.get("cleaned_users", 0))
    rem_u = cleanup_summary.get("remaining_users", 0)
    att_s = cleanup_summary.get("attempted_slots", cleanup_summary.get("cleaned_slots", 0))
    del_s = cleanup_summary.get("deleted_slots", cleanup_summary.get("cleaned_slots", 0))
    rem_s = cleanup_summary.get("remaining_slots", 0)
    if status == "SKIPPED_READONLY":
        return "`SKIPPED_READONLY` (read-only mode; zero fixtures created, zero deletes executed)."
    if status == "SKIPPED_KEEP_FIXTURES":
        return "`SKIPPED_KEEP_FIXTURES` (`--keep-fixtures` set; test records retained intentionally)."
    if status == "VERIFIED" and verified:
        return (
            f"`VERIFIED` — users: attempted `{att_u}`, deleted `{del_u}`, remaining `{rem_u}`; "
            f"slots: attempted `{att_s}`, deleted `{del_s}`, remaining `{rem_s}` (pre-existing records preserved)."
        )
    err = cleanup_summary.get("error", "unverified cleanup state")
    return (
        f"**`{status}` (NOT VERIFIED)** — users: attempted `{att_u}`, deleted `{del_u}`, remaining `{rem_u}`; "
        f"slots: attempted `{att_s}`, deleted `{del_s}`, remaining `{rem_s}`; error: `{err}`"
    )


def render_markdown_report(
    run_id: str,
    started_utc: str,
    cfg: ClusterConfig,
    results: List[ScenarioResult],
    cleanup_summary: Dict[str, Any],
) -> str:
    passed = sum(1 for r in results if r.status == "PASS")
    failed = sum(1 for r in results if r.status == "FAIL")
    skipped = sum(1 for r in results if r.status == "SKIPPED")
    safe_cfg = cfg.safe_summary()

    lines = [
        "# GatherSeat — Distributed System Verification Report",
        "",
        f"- **Profile:** `{safe_cfg['profile']}`",
        f"- **Run ID:** `{run_id}`",
        f"- **Executed (UTC):** `{started_utc}`",
        f"- **Overall Result:** **{passed} PASSED / {failed} FAILED / {skipped} SKIPPED** (total {len(results)})",
        f"- **Web Endpoint:** `{safe_cfg['web_base_url']}`",
        f"- **Database Target:** `{safe_cfg['db_target']}` (`mode={safe_cfg['db_connection_mode']}`, `readonly={safe_cfg['db_readonly_mode']}`)",
        f"- **RabbitMQ Target:** `{safe_cfg['amqp_target']}`",
        f"- **Erlang Node A:** `{safe_cfg['node_a']['health_url']}` (restaurants `{safe_cfg['node_a']['restaurants']}`)",
        f"- **Erlang Node B:** `{safe_cfg['node_b']['health_url']}` (restaurants `{safe_cfg['node_b']['restaurants']}`)",
        f"- **Concurrency / Fault Approvals:** `tiers={safe_cfg['stress_tiers']}`, `large_stress={safe_cfg['large_stress_approved']}`, `fault_injection={safe_cfg['fault_injection_approved']}`",
        f"- **Surgical Fixture Cleanup:** {_format_cleanup_line(cleanup_summary)}",
        "",
        "## Summary Matrix",
        "",
        "| ID | Scenario | Scope | Status | Duration (s) | Key Result |",
        "|---|---|---|---|---:|---|",
    ]
    for r in results:
        key_res = r.summary if r.status == "PASS" else (r.error or r.summary)
        lines.append(
            f"| **{r.test_id}** | {r.title} | `{r.scope}` | **{r.status}** | {r.duration_sec:.2f} | {key_res} |"
        )

    lines.append("")
    lines.append("## Detailed Findings & Verified Assertions")
    lines.append("")
    for r in results:
        lines.append(f"### {r.test_id} — {r.title} (`{r.status}`)")
        lines.append("")
        lines.append(f"- **Scope:** `{r.scope}` | **Duration:** `{r.duration_sec:.2f}s`")
        if r.summary:
            lines.append(f"- **Summary:** {r.summary}")
        if r.error:
            lines.append(f"- **Error:** `{r.error}`")
        if r.assertions:
            lines.append("- **Verified assertions:**")
            for a in r.assertions:
                lines.append(f"  - {a}")
        if r.details and r.test_id == "T3" and "tiers" in r.details:
            lines.append("")
            lines.append("| Tier (N) | Node | Rest / Table | Wall (s) | Median / P95 (ms) | HTTP Breakdown | DB Confirmed / Alloc |")
            lines.append("|---:|---|---|---:|---|---|---|")
            for t in r.details["tiers"]:
                lat = t.get("latency", {})
                dbm = t.get("db_metrics", {})
                lines.append(
                    f"| {t['concurrency']} | {t['node']} | rest `{t['restaurant_id']}` / table `{t['table_id']}` | "
                    f"{t['wall_sec']} | {lat.get('median_ms', '-')} / {lat.get('p95_ms', '-')} | "
                    f"`{t['http_breakdown']}` | `{dbm.get('confirmed_reservations')}` / `{dbm.get('table_allocations')}` |"
                )
        lines.append("")

    return "\n".join(lines)


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(description="GatherSeat distributed verification runner")
    p.add_argument("--profile", choices=["local", "university"], default="",
                   help="REQUIRED target profile: 'local' (Docker Compose) or 'university' (10.2.1.28-32)")
    p.add_argument("--suite", choices=["safe", "fault", "all"], default="safe",
                   help="Test suite preset (default: safe — zero service restarts)")
    p.add_argument("--tests", default="", help="Comma-separated explicit test IDs (e.g. T1,T2,T3)")
    p.add_argument("--tiers", default="", help="Override T3 stress tiers (university defaults to 2; >2 requires --allow-large-stress)")
    p.add_argument("--web-url", default="", help="Override web base URL (must still match selected profile isolation)")
    p.add_argument("--db-ssh-tunnel", action="store_true",
                   help="University profile only: connect to MySQL via explicit local SSH tunnel (default 127.0.0.1:13306)")
    p.add_argument("--db-tunnel-port", type=int, default=None,
                   help="Local forwarded port for --db-ssh-tunnel (default: 13306; refuses 3306 and 3307)")
    p.add_argument("--db-readonly", action="store_true",
                   help="Use dedicated read-only DB account (gatherseat_ro / GATHERSEAT_UNIPI_DB_RO_PASSWORD) and allow only read-only tests (T8)")
    p.add_argument("--db-user", default="",
                   help="Override DB username (e.g. a dedicated localhost test user when using --db-ssh-tunnel)")
    p.add_argument("--amqp-ssh-tunnel", action="store_true",
                   help="University profile only: connect to RabbitMQ via explicit local SSH tunnel (default 127.0.0.1:25672)")
    p.add_argument("--amqp-tunnel-port", type=int, default=None,
                   help="Local forwarded port for --amqp-ssh-tunnel (default: 25672; refuses 5672 and 15672)")
    p.add_argument("--allow-deadline-backdate", action="store_true",
                   help="Opt-in: allow T10B to UPDATE waitlist_offer.deadline_at to test Erlang sweeper expiry (requires MySQL UPDATE privilege; disabled by default for gatherseat_test)")
    p.add_argument("--allow-large-stress", action="store_true",
                   help="Explicitly authorize >2 concurrent booking requests on --profile university (e.g. 10,25,50,100)")
    p.add_argument("--allow-fault-injection", action="store_true",
                   help="Explicitly authorize fault-injection tests (T5, T6, T7, T9)")
    p.add_argument("--ssh-faults", action="store_true",
                   help="Run fault commands via passwordless SSH instead of manual operator prompts")
    p.add_argument("--manual-faults", action="store_true",
                   help="Prompt operator to perform each fault action manually (default for fault suite)")
    p.add_argument("--dry-run", action="store_true",
                   help="Print planned tests and sanitized config without touching any server")
    p.add_argument("--keep-fixtures", action="store_true",
                   help="Skip cleanup of this run's isolated test users/slots (for debugging)")
    p.add_argument("--report-md", default="", help="Write professor-ready Markdown report to PATH")
    p.add_argument("--report-json", default="", help="Write structured JSON report to PATH")
    return p


def main(argv=None) -> int:
    args = build_parser().parse_args(argv)
    try:
        cfg = ClusterConfig.for_profile(args.profile or None)
    except ValueError as exc:
        print(f"REFUSED: {exc}", file=sys.stderr)
        return 2

    if args.web_url:
        cfg.web_base_url = args.web_url.rstrip("/")
        try:
            cfg.validate_profile_isolation()
        except ValueError as exc:
            print(f"REFUSED: {exc}", file=sys.stderr)
            return 2

    if args.db_tunnel_port is not None and not args.db_ssh_tunnel:
        print("REFUSED: --db-tunnel-port requires --db-ssh-tunnel.", file=sys.stderr)
        return 2

    if args.db_ssh_tunnel:
        try:
            cfg.enable_db_ssh_tunnel(local_port=args.db_tunnel_port)
        except ValueError as exc:
            print(f"REFUSED: {exc}", file=sys.stderr)
            return 2

    if args.amqp_tunnel_port is not None and not args.amqp_ssh_tunnel:
        print("REFUSED: --amqp-tunnel-port requires --amqp-ssh-tunnel.", file=sys.stderr)
        return 2

    if args.amqp_ssh_tunnel:
        try:
            cfg.enable_amqp_ssh_tunnel(local_port=args.amqp_tunnel_port)
        except ValueError as exc:
            print(f"REFUSED: {exc}", file=sys.stderr)
            return 2

    if args.db_readonly:
        cfg.enable_db_readonly(user=args.db_user or None)
    elif args.db_user:
        cfg.db_user = args.db_user.strip()

    if args.allow_deadline_backdate:
        if cfg.db_readonly:
            print("REFUSED: --allow-deadline-backdate cannot be combined with --db-readonly.", file=sys.stderr)
            return 2
        cfg.allow_deadline_backdate = True

    if args.allow_large_stress:
        cfg.allow_large_stress = True
        cfg.concurrent_table_racers = 10
        cfg.group_competitors = 5
        if not args.tiers and cfg.profile == "university":
            cfg.stress_tiers = [10, 25, 50, 100]

    if args.tiers:
        cfg.stress_tiers = [int(x.strip()) for x in args.tiers.split(",") if x.strip()]

    cfg.allow_fault_injection = bool(args.allow_fault_injection)
    cfg.manual_faults = not args.ssh_faults

    selected = select_tests(args.suite, args.tests)
    fault_selected = [t for t in selected if t in FAULT_TEST_IDS]
    non_readonly_selected = [t for t in selected if t not in READONLY_TEST_IDS]

    if cfg.db_readonly and non_readonly_selected:
        print(
            f"REFUSED: --db-readonly permits only strictly read-only tests {sorted(READONLY_TEST_IDS)}; "
            f"refused write test(s): {non_readonly_selected}.",
            file=sys.stderr,
        )
        return 2

    if args.dry_run:
        tunnels = []
        if cfg.db_ssh_tunnel:
            tunnels.append("DB SSH TUNNEL")
        if cfg.amqp_ssh_tunnel:
            tunnels.append("AMQP SSH TUNNEL")
        mode_tag = f"{cfg.profile.upper()} PROFILE" + (f" + {' + '.join(tunnels)}" if tunnels else "")
        print(f"=== GatherSeat Distributed Test Suite [{mode_tag}] (DRY RUN — no servers contacted) ===")
        print("Sanitized config:", json.dumps(cfg.safe_summary(), indent=2))
        print("Selected tests:", ", ".join(selected))
        if cfg.db_ssh_tunnel and cfg.db_user == "gatherseat_app":
            print(
                "AUTH NOTE (MySQL tunnel): 'gatherseat_app' is only granted for '10.2.1.%' and cannot authenticate "
                "over 127.0.0.1. Use --db-readonly (dedicated 'gatherseat_ro'@'127.0.0.1') for T8, or pass "
                "--db-user <loopback_test_user> for write tests over the tunnel."
            )
        if cfg.allow_deadline_backdate and cfg.db_user == "gatherseat_test":
            print(
                "PRIVILEGE NOTE: --allow-deadline-backdate executes UPDATE on waitlist_offer, which requires "
                "MySQL UPDATE privilege (not granted to SELECT/INSERT/DELETE-only gatherseat_test)."
            )
        try:
            cfg.validate_stress_approval()
        except PermissionError as exc:
            print(f"GATE NOTE (large stress): {exc}")
        if fault_selected and not cfg.allow_fault_injection:
            print(f"GATE NOTE (fault injection): Fault tests {fault_selected} require --allow-fault-injection when executing live.")
        return 0

    try:
        cfg.validate_stress_approval()
    except PermissionError as exc:
        print(f"REFUSED: {exc}", file=sys.stderr)
        return 2

    if fault_selected and not cfg.allow_fault_injection:
        print(
            f"REFUSED: Fault-injection tests {fault_selected} require explicit --allow-fault-injection.",
            file=sys.stderr,
        )
        return 2

    run_id = uuid.uuid4().hex[:10]
    started_utc = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    db = DbInspector(cfg, run_id)
    amqp = AmqpHelper(cfg)
    pool = SessionPool(cfg, db, run_id)
    results: List[ScenarioResult] = []
    cleanup_summary: Dict[str, Any] = {
        "status": "NOT_RUN",
        "verified": False,
        "attempted_users": 0,
        "deleted_users": 0,
        "remaining_users": 0,
        "attempted_slots": 0,
        "deleted_slots": 0,
        "remaining_slots": 0,
        "cleaned_users": 0,
        "cleaned_slots": 0,
    }

    print(f"=== GatherSeat Distributed Test Run `{run_id}` ===")
    print("Target:", json.dumps(cfg.safe_summary()))
    db.snapshot_existing_counts()
    print(f"Pre-test existing DB baseline captured: {db.baseline_counts}")

    def exec_one(tid: str, title: str, scope: str, fn) -> ScenarioResult:
        print(f"\n--> Running {tid}: {title}...")
        t0 = time.perf_counter()
        try:
            res = fn()
            print(f"    {res.status} ({res.duration_sec:.2f}s): {res.summary}")
            return res
        except Exception as exc:
            elapsed = round(time.perf_counter() - t0, 2)
            print(f"    FAIL ({elapsed:.2f}s): {exc}", file=sys.stderr)
            return ScenarioResult(
                test_id=tid, title=title, scope=scope, status="FAIL",
                duration_sec=elapsed, error=f"{type(exc).__name__}: {exc}",
            )

    try:
        ran_t6_t7 = False
        for tid in selected:
            if tid == "T1":
                results.append(exec_one("T1", "End-to-End Dual-Node Flow", "full-distributed-e2e",
                                        lambda: run_t1_e2e_dual_node(cfg, db, pool)))
            elif tid == "T2":
                results.append(exec_one("T2", "Concurrent Same-Table & Cross-Node Isolation", "full-distributed-e2e",
                                        lambda: run_t2_concurrent_table_and_cross_node(cfg, db, pool)))
            elif tid == "T3":
                results.append(exec_one("T3", f"Double-Booking Stress (tiers={cfg.stress_tiers})", "full-distributed-e2e",
                                        lambda: run_t3_stress_10_25_50_100(cfg, db, pool)))
            elif tid == "T4":
                results.append(exec_one("T4", "Idempotency Under Replays", "full-distributed-e2e",
                                        lambda: run_t4_idempotency(cfg, db, pool)))
            elif tid == "T5":
                results.append(exec_one("T5", "Erlang Consumer Crash & OTP Recovery", "fault-recovery",
                                        lambda: run_t5_erlang_consumer_crash(cfg, db, pool)))
            elif tid in ("T6", "T7") and not ran_t6_t7:
                ran_t6_t7 = True
                print("\n--> Running T6 & T7: Node A Offline Isolation + Restart Recovery...")
                t0 = time.perf_counter()
                try:
                    r6, r7 = run_t6_t7_node_offline_and_recovery(cfg, db, pool, amqp)
                    if "T6" in selected:
                        results.append(r6)
                        print(f"    T6 {r6.status} ({r6.duration_sec:.2f}s): {r6.summary}")
                    if "T7" in selected:
                        results.append(r7)
                        print(f"    T7 {r7.status} ({r7.duration_sec:.2f}s): {r7.summary}")
                except Exception as exc:
                    elapsed = round(time.perf_counter() - t0, 2)
                    for sub in ("T6", "T7"):
                        if sub in selected:
                            results.append(ScenarioResult(
                                test_id=sub, title="Node A Isolation / Restart Recovery",
                                scope="fault-recovery", status="FAIL",
                                duration_sec=elapsed, error=f"{type(exc).__name__}: {exc}",
                            ))
            elif tid == "T8":
                results.append(exec_one("T8", "Database Persistence & Consistency Audit", "db-audit",
                                        lambda: run_t8_db_consistency_audit(db)))
            elif tid == "T9":
                results.append(exec_one("T9", "RabbitMQ Disconnect & Auto-Reconnect", "fault-recovery",
                                        lambda: run_t9_rabbitmq_disconnect_reconnect(cfg, db, pool, amqp)))
            elif tid == "T10A":
                results.append(exec_one("T10A", "Group Booking Lifecycle & Outbox (HTTP E2E, Node A & B)", "full-distributed-e2e",
                                        lambda: run_t10a_group_bookings(cfg, db, pool)))
            elif tid == "T10B":
                results.append(exec_one("T10B", "Waiting-List Promotion & Acceptance (Broker->Erlang->DB, Node A & B)", "broker-erlang-db",
                                        lambda: run_t10b_waitlist_concurrency(cfg, db, pool, amqp)))
            elif tid == "T10":
                results.append(exec_one("T10", "Group & Waitlist Concurrency (Node A & B)", "full-distributed-e2e",
                                        lambda: run_t10_group_and_waitlist_concurrency(cfg, db, pool, amqp)))
    finally:
        if args.keep_fixtures:
            cleanup_summary = {
                "status": "SKIPPED_KEEP_FIXTURES",
                "verified": False,
                "attempted_users": len(set(db.created_user_ids)),
                "deleted_users": 0,
                "remaining_users": len(set(db.created_user_ids)),
                "attempted_slots": len(set(db.created_slots)),
                "deleted_slots": 0,
                "remaining_slots": len(set(db.created_slots)),
                "cleaned_users": 0,
                "cleaned_slots": 0,
            }
            print(f"\nSurgical cleanup skipped (--keep-fixtures): {cleanup_summary}")
        else:
            cleanup_t0 = time.perf_counter()
            try:
                cleanup_summary = db.cleanup_test_run_only()
                cleanup_elapsed = round(time.perf_counter() - cleanup_t0, 2)
                if cleanup_summary.get("verified") is True:
                    print(f"\nSurgical cleanup verified ({cleanup_summary.get('status')}): {cleanup_summary}")
                else:
                    cleanup_summary["status"] = "FAILED"
                    err_msg = cleanup_summary.get(
                        "error",
                        f"Cleanup did not verify zero residual records: {cleanup_summary}",
                    )
                    print(f"\nCLEANUP FAILED: {err_msg}", file=sys.stderr)
                    results.append(
                        ScenarioResult(
                            test_id="CLEANUP",
                            title="Surgical Test-Run Fixture Cleanup & Verification",
                            scope="cleanup",
                            status="FAIL",
                            duration_sec=cleanup_elapsed,
                            summary="Attempted cleanup left residual current-run test fixtures.",
                            details=cleanup_summary,
                            error=err_msg,
                        )
                    )
            except Exception as exc:
                cleanup_elapsed = round(time.perf_counter() - cleanup_t0, 2)
                err_msg = f"{type(exc).__name__}: {exc}"
                cleanup_summary = {
                    "status": "FAILED",
                    "verified": False,
                    "attempted_users": len(set(db.created_user_ids)),
                    "deleted_users": 0,
                    "remaining_users": len(set(db.created_user_ids)),
                    "attempted_slots": len(set(db.created_slots)),
                    "deleted_slots": 0,
                    "remaining_slots": len(set(db.created_slots)),
                    "cleaned_users": 0,
                    "cleaned_slots": 0,
                    "error": err_msg,
                }
                print(f"\nCLEANUP FAILED: {err_msg}", file=sys.stderr)
                results.append(
                    ScenarioResult(
                        test_id="CLEANUP",
                        title="Surgical Test-Run Fixture Cleanup & Verification",
                        scope="cleanup",
                        status="FAIL",
                        duration_sec=cleanup_elapsed,
                        summary="Cleanup failed before verifying deletion of current-run fixtures.",
                        details=cleanup_summary,
                        error=err_msg,
                    )
                )

    md = render_markdown_report(run_id, started_utc, cfg, results, cleanup_summary)
    if args.report_md:
        out_md = Path(args.report_md)
        out_md.parent.mkdir(parents=True, exist_ok=True)
        out_md.write_text(md, encoding="utf-8")
        print(f"Markdown report written to: {out_md}")
    if args.report_json:
        out_json = Path(args.report_json)
        out_json.parent.mkdir(parents=True, exist_ok=True)
        payload = {
            "run_id": run_id,
            "started_utc": started_utc,
            "config": cfg.safe_summary(),
            "cleanup": cleanup_summary,
            "results": [r.__dict__ for r in results],
        }
        out_json.write_text(json.dumps(payload, indent=2), encoding="utf-8")
        print(f"JSON report written to: {out_json}")

    failed = sum(1 for r in results if r.status == "FAIL")
    print(f"\n=== Finished: {len(results) - failed}/{len(results)} PASSED, {failed} FAILED ===")
    return 1 if failed else 0


if __name__ == "__main__":
    raise SystemExit(main())
