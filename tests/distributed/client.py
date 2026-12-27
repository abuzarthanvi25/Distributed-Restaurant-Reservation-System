"""Real HTTP (session + CSRF), AMQP (waitlist RPC & queue inspection), and MySQL invariant helpers.

Uses only Python stdlib for HTTP (urllib + CookieJar), plus the project's existing
`mysql-connector-python` and `pika` packages so no extra dependencies are required.
"""

from dataclasses import dataclass
from datetime import datetime, timedelta
import http.cookiejar
import json
import re
import time
from typing import Any, Dict, List, Optional, Tuple
import urllib.error
import urllib.parse
import urllib.request
import uuid

from tests.distributed.config import ClusterConfig

_CSRF_INPUT_RE = re.compile(r'<input[^>]*name=["\']csrf["\'][^>]*value=["\']([^"\']+)["\']', re.I)
_CSRF_INPUT_ALT_RE = re.compile(r'<input[^>]*value=["\']([^"\']+)["\'][^>]*name=["\']csrf["\']', re.I)
_CSRF_META_RE = re.compile(r'<meta[^>]*name=["\']csrf["\'][^>]*content=["\']([^"\']+)["\']', re.I)
_CSRF_META_ALT_RE = re.compile(r'<meta[^>]*content=["\']([^"\']+)["\'][^>]*name=["\']csrf["\']', re.I)


def extract_csrf_token(html: str) -> Optional[str]:
    """Extract the session CSRF token from GatherSeat's hidden form input or <meta name='csrf'>."""
    for pattern in (_CSRF_META_RE, _CSRF_META_ALT_RE, _CSRF_INPUT_RE, _CSRF_INPUT_ALT_RE):
        match = pattern.search(html)
        if match:
            return match.group(1)
    return None


@dataclass
class HttpApiReply:
    status: int
    body: Dict[str, Any]
    raw_text: str
    elapsed_ms: float

    @property
    def outcome(self) -> Optional[str]:
        data = self.body.get("data")
        if isinstance(data, dict):
            return data.get("outcome")
        return None


class GatherSeatHttpClient:
    """One authenticated customer session against Tomcat (JSESSIONID cookie + X-CSRF-Token)."""

    def __init__(self, base_url: str, timeout: float = 15.0):
        self.base_url = base_url.rstrip("/")
        self.timeout = timeout
        self.cookies = http.cookiejar.CookieJar()
        self.opener = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(self.cookies))
        self.csrf_token: Optional[str] = None
        self.email: Optional[str] = None

    def _raw_request(
        self,
        method: str,
        path: str,
        data: Optional[bytes] = None,
        headers: Optional[Dict[str, str]] = None,
    ) -> Tuple[int, str, float]:
        url = path if path.startswith("http://") or path.startswith("https://") else f"{self.base_url}{path}"
        req = urllib.request.Request(url, data=data, method=method, headers=headers or {})
        t0 = time.perf_counter()
        try:
            with self.opener.open(req, timeout=self.timeout) as resp:
                status = resp.getcode()
                text = resp.read().decode("utf-8", errors="replace")
        except urllib.error.HTTPError as err:
            status = err.code
            text = err.read().decode("utf-8", errors="replace")
        elapsed_ms = (time.perf_counter() - t0) * 1000.0
        return status, text, elapsed_ms

    def get_json(self, path_or_url: str) -> HttpApiReply:
        status, text, elapsed_ms = self._raw_request(
            "GET", path_or_url, headers={"Accept": "application/json"}
        )
        try:
            body = json.loads(text) if text else {}
        except json.JSONDecodeError:
            body = {}
        return HttpApiReply(status=status, body=body, raw_text=text, elapsed_ms=elapsed_ms)

    def post_json(self, path: str, payload: Dict[str, Any]) -> HttpApiReply:
        if not self.csrf_token:
            raise RuntimeError("CSRF token not initialized; call register() or login() first")
        raw = json.dumps(payload).encode("utf-8")
        status, text, elapsed_ms = self._raw_request(
            "POST",
            path,
            data=raw,
            headers={
                "Content-Type": "application/json",
                "Accept": "application/json",
                "X-CSRF-Token": self.csrf_token,
            },
        )
        try:
            body = json.loads(text) if text else {}
        except json.JSONDecodeError:
            body = {}
        return HttpApiReply(status=status, body=body, raw_text=text, elapsed_ms=elapsed_ms)

    def register(self, name: str, email: str, password: str) -> None:
        status, html, _ = self._raw_request("GET", "/register.jsp")
        if status != 200:
            raise RuntimeError(f"GET /register.jsp returned HTTP {status}")
        csrf = extract_csrf_token(html)
        if not csrf:
            raise RuntimeError("Could not extract CSRF token from /register.jsp")

        form = urllib.parse.urlencode(
            {"csrf": csrf, "name": name, "email": email, "password": password}
        ).encode("utf-8")
        status, post_html, _ = self._raw_request(
            "POST",
            "/register",
            data=form,
            headers={"Content-Type": "application/x-www-form-urlencoded"},
        )
        if status != 200 or 'class="form-error"' in post_html:
            raise RuntimeError(f"Registration failed for {email} (HTTP {status})")
        post_csrf = extract_csrf_token(post_html)
        if not post_csrf:
            _, rest_html, _ = self._raw_request("GET", "/restaurants.jsp")
            post_csrf = extract_csrf_token(rest_html)
        if not post_csrf:
            raise RuntimeError(f"Could not extract post-registration CSRF token for {email}")
        self.csrf_token = post_csrf
        self.email = email

    def login(self, email: str, password: str) -> None:
        status, html, _ = self._raw_request("GET", "/index.jsp")
        if status != 200:
            raise RuntimeError(f"GET /index.jsp returned HTTP {status}")
        csrf = extract_csrf_token(html)
        if not csrf:
            raise RuntimeError("Could not extract CSRF token from /index.jsp")

        form = urllib.parse.urlencode(
            {"csrf": csrf, "email": email, "password": password}
        ).encode("utf-8")
        status, post_html, _ = self._raw_request(
            "POST",
            "/login",
            data=form,
            headers={"Content-Type": "application/x-www-form-urlencoded"},
        )
        if status != 200 or 'class="form-error"' in post_html:
            raise RuntimeError(f"Login failed for {email} (HTTP {status})")
        post_csrf = extract_csrf_token(post_html)
        if not post_csrf:
            _, rest_html, _ = self._raw_request("GET", "/restaurants.jsp")
            post_csrf = extract_csrf_token(rest_html)
        if not post_csrf:
            raise RuntimeError(f"Could not extract post-login CSRF token for {email}")
        self.csrf_token = post_csrf
        self.email = email

    def book(
        self,
        restaurant_id: int,
        slot_id: int,
        guests: int,
        table_id: Optional[int] = None,
        request_id: Optional[str] = None,
    ) -> HttpApiReply:
        payload: Dict[str, Any] = {
            "restaurantId": restaurant_id,
            "slotId": slot_id,
            "guests": guests,
            "requestId": request_id or uuid.uuid4().hex[:24],
        }
        if table_id is not None:
            payload["tableId"] = table_id
        return self.post_json("/api/bookings", payload)

    def cancel_booking(self, reservation_id: int, request_id: Optional[str] = None) -> HttpApiReply:
        return self.post_json(
            f"/api/bookings/{reservation_id}/cancel",
            {"requestId": request_id or uuid.uuid4().hex[:24]},
        )

    def my_bookings(self) -> HttpApiReply:
        return self.get_json("/api/my-bookings")

    def create_group(
        self,
        restaurant_id: int,
        slot_id: int,
        invitees: List[str],
        table_id: Optional[int] = None,
        request_id: Optional[str] = None,
    ) -> HttpApiReply:
        payload: Dict[str, Any] = {
            "restaurantId": restaurant_id,
            "slotId": slot_id,
            "invitees": invitees,
            "requestId": request_id or uuid.uuid4().hex[:24],
        }
        if table_id is not None:
            payload["tableId"] = table_id
        return self.post_json("/api/groups", payload)

    def respond_group(
        self, group_id: int, response: str, request_id: Optional[str] = None
    ) -> HttpApiReply:
        return self.post_json(
            f"/api/groups/{group_id}/respond",
            {"response": response, "requestId": request_id or uuid.uuid4().hex[:24]},
        )

    def cancel_group(self, group_id: int, request_id: Optional[str] = None) -> HttpApiReply:
        return self.post_json(
            f"/api/groups/{group_id}/cancel",
            {"requestId": request_id or uuid.uuid4().hex[:24]},
        )

    def get_group(self, group_id: int) -> HttpApiReply:
        return self.get_json(f"/api/groups/{group_id}")


class AmqpHelper:
    """Direct RabbitMQ helper for queue depth inspection and waitlist RPC (Erlang -> MySQL)."""

    def __init__(self, cfg: ClusterConfig):
        self.cfg = cfg

    def _connect(self):
        import pika

        if not self.cfg.amqp_password:
            raise RuntimeError(
                f"{self.cfg.amqp_password_env_var} is required for profile '{self.cfg.profile}'"
            )
        creds = pika.PlainCredentials(self.cfg.amqp_user, self.cfg.amqp_password)
        params = pika.ConnectionParameters(
            host=self.cfg.amqp_host,
            port=self.cfg.amqp_port,
            virtual_host=self.cfg.amqp_vhost,
            credentials=creds,
            socket_timeout=5,
            blocked_connection_timeout=10,
        )
        return pika.BlockingConnection(params)

    def queue_message_count(self, restaurant_id: int) -> int:
        conn = self._connect()
        try:
            ch = conn.channel()
            res = ch.queue_declare(queue=f"gatherseat.restaurant.{restaurant_id}", passive=True)
            return int(res.method.message_count)
        finally:
            conn.close()

    def rpc(self, restaurant_id: int, command: Dict[str, Any], timeout_sec: float = 15.0) -> Dict[str, Any]:
        import pika

        conn = self._connect()
        try:
            ch = conn.channel()
            ch.confirm_delivery()
            reply_q = ch.queue_declare(queue="", exclusive=True, auto_delete=True).method.queue
            correlation = uuid.uuid4().hex
            ch.basic_publish(
                exchange="gatherseat.commands.v1",
                routing_key=f"restaurant.{restaurant_id}",
                body=json.dumps(command).encode("utf-8"),
                mandatory=True,
                properties=pika.BasicProperties(
                    reply_to=reply_q,
                    correlation_id=correlation,
                    content_type="application/json",
                    delivery_mode=2,
                ),
            )
            deadline = time.monotonic() + timeout_sec
            while time.monotonic() < deadline:
                method, props, body = ch.basic_get(reply_q, auto_ack=True)
                if method and props.correlation_id == correlation:
                    return json.loads(body.decode("utf-8"))
                conn.sleep(0.05)
            raise TimeoutError(f"No AMQP reply for {command.get('operation')} within {timeout_sec}s")
        finally:
            conn.close()


def evaluate_slot_invariants(
    allocations: List[Tuple[int, Optional[int], Optional[int], Optional[int], int]],
    confirmed_reservations: List[Tuple[int, int, int, int, int]],
    expected_single_table_id: Optional[int] = None,
    max_fitting_tables: Optional[int] = None,
) -> List[str]:
    """Pure physical-allocation invariant evaluator (unit-testable offline).

    Parameters:
      allocations: list of (alloc_id, reservation_id, group_id, offer_id, table_id) for one slot
      confirmed_reservations: list of (res_id, customer_id, table_id, guests, table_capacity) for one slot
      expected_single_table_id: if set, asserts at most 1 allocation and 1 reservation on that table
      max_fitting_tables: if set, asserts confirmed count <= max_fitting_tables
    Returns list of violation strings (empty list means all invariants hold).
    """
    violations: List[str] = []

    alloc_tables = [row[4] for row in allocations]
    if len(alloc_tables) != len(set(alloc_tables)):
        violations.append(f"Duplicate physical table_id in table_allocation: {alloc_tables}")

    res_tables = [row[2] for row in confirmed_reservations]
    if len(res_tables) != len(set(res_tables)):
        violations.append(f"Double-booked physical table_id in CONFIRMED reservations: {res_tables}")

    res_customers = [row[1] for row in confirmed_reservations]
    if len(res_customers) != len(set(res_customers)):
        violations.append(f"Customer holds multiple CONFIRMED reservations in same slot: {res_customers}")

    alloc_res_ids = {row[1] for row in allocations if row[1] is not None}
    conf_res_ids = {row[0] for row in confirmed_reservations}
    if alloc_res_ids != conf_res_ids:
        violations.append(
            f"Mismatch between table_allocation.reservation_id ({sorted(alloc_res_ids)}) "
            f"and CONFIRMED reservations ({sorted(conf_res_ids)})"
        )

    for res_id, _cust, table_id, guests, cap in confirmed_reservations:
        if guests > cap:
            violations.append(f"Reservation {res_id} has {guests} guests > table {table_id} capacity {cap}")

    if expected_single_table_id is not None:
        on_table = [r for r in confirmed_reservations if r[2] == expected_single_table_id]
        if len(on_table) > 1:
            violations.append(
                f"Single-table double booking on table {expected_single_table_id}: {len(on_table)} reservations"
            )

    if max_fitting_tables is not None and len(confirmed_reservations) > max_fitting_tables:
        violations.append(
            f"Confirmed reservations ({len(confirmed_reservations)}) exceed fitting tables ({max_fitting_tables})"
        )

    return violations


class DbInspector:
    """Non-destructive MySQL inspector & surgical test-fixture manager."""

    def __init__(self, cfg: ClusterConfig, run_id: str):
        self.cfg = cfg
        self.run_id = run_id
        self.email_prefix = f"dist-test-{run_id}-"
        self.created_slots: List[int] = []
        self.created_user_ids: List[int] = []
        self.known_group_ids: List[int] = []
        self.baseline_counts: Dict[str, int] = {}

    def connect(self):
        import mysql.connector

        if not self.cfg.db_password:
            raise RuntimeError(
                f"{self.cfg.db_password_env_var} is required for profile '{self.cfg.profile}'"
            )
        return mysql.connector.connect(
            host=self.cfg.db_host,
            port=self.cfg.db_port,
            user=self.cfg.db_user,
            password=self.cfg.db_password,
            database=self.cfg.db_name,
            connection_timeout=10,
        )

    def query(self, sql: str, params: Tuple[Any, ...] = ()) -> List[Tuple[Any, ...]]:
        conn = self.connect()
        try:
            cur = conn.cursor()
            cur.execute(sql, params)
            return cur.fetchall()
        finally:
            conn.close()

    def execute(self, sql: str, params: Tuple[Any, ...] = ()) -> None:
        if self.cfg.db_readonly:
            raise PermissionError("Refused SQL write while --db-readonly mode is active.")
        conn = self.connect()
        try:
            cur = conn.cursor()
            cur.execute(sql, params)
            conn.commit()
        finally:
            conn.close()

    def snapshot_existing_counts(self) -> Dict[str, int]:
        """Count non-test records before the suite runs so we can prove zero existing data loss."""
        like = f"{self.email_prefix}%"
        counts = {
            "existing_users": self.query(
                "SELECT COUNT(*) FROM app_user WHERE email NOT LIKE %s", (like,)
            )[0][0],
            "existing_restaurants": self.query("SELECT COUNT(*) FROM restaurant")[0][0],
            "existing_tables": self.query("SELECT COUNT(*) FROM dining_table")[0][0],
            "existing_reservations": self.query(
                "SELECT COUNT(*) FROM reservation r JOIN app_user u ON u.id = r.customer_id "
                "WHERE u.email NOT LIKE %s",
                (like,),
            )[0][0],
        }
        self.baseline_counts = counts
        return counts

    def get_tables(self, restaurant_id: int) -> List[Tuple[int, int, int]]:
        """Return [(table_id, table_number, capacity), ...] sorted by capacity, id."""
        return [
            (int(r[0]), int(r[1]), int(r[2]))
            for r in self.query(
                "SELECT id, table_number, capacity FROM dining_table "
                "WHERE restaurant_id = %s ORDER BY capacity ASC, id ASC",
                (restaurant_id,),
            )
        ]

    def create_isolated_slot(self, restaurant_ids: List[int]) -> int:
        """Create a unique far-future dining slot (+400 days) offered at the specified restaurants."""
        if self.cfg.db_readonly:
            raise PermissionError("Refused slot creation while --db-readonly mode is active.")
        day_offset = 400 + len(self.created_slots) * 2
        start = (datetime.now() + timedelta(days=day_offset)).replace(
            hour=19, minute=0, second=0, microsecond=0
        )
        end = start + timedelta(hours=2)
        conn = self.connect()
        try:
            cur = conn.cursor()
            cur.execute("INSERT INTO dining_slot (starts_at, ends_at) VALUES (%s, %s)", (start, end))
            slot_id = int(cur.lastrowid)
            for rid in restaurant_ids:
                cur.execute(
                    "INSERT INTO restaurant_slot (restaurant_id, slot_id) VALUES (%s, %s)",
                    (rid, slot_id),
                )
            conn.commit()
            self.created_slots.append(slot_id)
            return slot_id
        finally:
            conn.close()

    def lookup_user_id(self, email: str) -> int:
        rows = self.query("SELECT id FROM app_user WHERE email = %s", (email,))
        if not rows:
            raise RuntimeError(f"User not found in MySQL: {email}")
        uid = int(rows[0][0])
        if uid not in self.created_user_ids:
            self.created_user_ids.append(uid)
        return uid

    def get_reservation_state(self, reservation_id: int) -> Optional[Dict[str, Any]]:
        """Read-only lookup of a reservation's status, ownership, placement, and active allocation count."""
        rows = self.query(
            "SELECT r.id, r.customer_id, r.table_id, t.restaurant_id, r.slot_id, r.guests, r.status, "
            "       (SELECT COUNT(*) FROM table_allocation ta WHERE ta.reservation_id = r.id) AS alloc_count "
            "FROM reservation r "
            "JOIN dining_table t ON t.id = r.table_id "
            "WHERE r.id = %s",
            (reservation_id,),
        )
        if not rows:
            return None
        r = rows[0]
        return {
            "id": int(r[0]),
            "customer_id": int(r[1]),
            "table_id": int(r[2]),
            "restaurant_id": int(r[3]),
            "slot_id": int(r[4]),
            "guests": int(r[5]),
            "status": str(r[6]),
            "allocation_count": int(r[7]),
        }

    def get_group_state(self, group_id: int) -> Optional[Dict[str, Any]]:
        """Read-only lookup of a group booking's status, deadline, reservation, allocation, members, and outbox."""
        rows = self.query(
            "SELECT g.id, g.restaurant_id, g.slot_id, g.organizer_id, g.table_id, g.guests, g.status, "
            "       g.reservation_id, (g.deadline_at > NOW(6)) AS deadline_in_future, "
            "       (SELECT COUNT(*) FROM table_allocation ta WHERE ta.group_id = g.id) AS group_alloc_count "
            "FROM group_booking g WHERE g.id = %s",
            (group_id,),
        )
        if not rows:
            return None
        r = rows[0]
        member_rows = self.query(
            "SELECT response, COUNT(*) FROM group_member WHERE group_id = %s GROUP BY response",
            (group_id,),
        )
        member_counts = {str(m[0]): int(m[1]) for m in member_rows}
        outbox_rows = self.query(
            "SELECT COUNT(*), COALESCE(SUM(CASE WHEN published_at IS NULL THEN 1 ELSE 0 END), 0) "
            "FROM event_outbox WHERE CAST(payload->>'$.group_id' AS UNSIGNED) = %s",
            (group_id,),
        )
        return {
            "id": int(r[0]),
            "restaurant_id": int(r[1]),
            "slot_id": int(r[2]),
            "organizer_id": int(r[3]),
            "table_id": int(r[4]),
            "guests": int(r[5]),
            "status": str(r[6]),
            "reservation_id": int(r[7]) if r[7] is not None else None,
            "deadline_in_future": bool(r[8]),
            "group_allocation_count": int(r[9]),
            "member_counts": member_counts,
            "outbox_total": int(outbox_rows[0][0]) if outbox_rows else 0,
            "outbox_pending": int(outbox_rows[0][1]) if outbox_rows else 0,
        }

    def get_waitlist_offer_state(self, offer_id: int) -> Optional[Dict[str, Any]]:
        """Read-only lookup of a waitlist offer, its entry status, deadline, reservation, and active allocation."""
        rows = self.query(
            "SELECT o.id, o.entry_id, o.restaurant_id, o.slot_id, o.table_id, o.customer_id, o.guests, "
            "       o.status, o.reservation_id, (o.deadline_at > NOW(6)) AS deadline_in_future, "
            "       e.status AS entry_status, "
            "       (SELECT COUNT(*) FROM table_allocation ta WHERE ta.offer_id = o.id) AS offer_alloc_count "
            "FROM waitlist_offer o "
            "JOIN waitlist_entry e ON e.id = o.entry_id "
            "WHERE o.id = %s",
            (offer_id,),
        )
        if not rows:
            return None
        r = rows[0]
        return {
            "id": int(r[0]),
            "entry_id": int(r[1]),
            "restaurant_id": int(r[2]),
            "slot_id": int(r[3]),
            "table_id": int(r[4]),
            "customer_id": int(r[5]),
            "guests": int(r[6]),
            "status": str(r[7]),
            "reservation_id": int(r[8]) if r[8] is not None else None,
            "deadline_in_future": bool(r[9]),
            "entry_status": str(r[10]),
            "offer_allocation_count": int(r[11]),
        }

    def wait_for_outbox_published(
        self, group_id: int, min_events: int = 1, timeout_sec: float = 15.0
    ) -> Dict[str, int]:
        """Poll event_outbox (read-only) until Erlang gw_outbox has published all events for group_id."""
        deadline = time.monotonic() + timeout_sec
        last = {"total": 0, "pending": 0}
        while time.monotonic() < deadline:
            rows = self.query(
                "SELECT COUNT(*), COALESCE(SUM(CASE WHEN published_at IS NULL THEN 1 ELSE 0 END), 0) "
                "FROM event_outbox WHERE CAST(payload->>'$.group_id' AS UNSIGNED) = %s",
                (group_id,),
            )
            total = int(rows[0][0]) if rows else 0
            pending = int(rows[0][1]) if rows else 0
            last = {"total": total, "pending": pending}
            if total >= min_events and pending == 0:
                return last
            time.sleep(0.25)
        raise TimeoutError(
            f"event_outbox for group {group_id} did not finish publishing within {timeout_sec}s: {last}"
        )

    def check_slot_invariants(
        self,
        slot_id: int,
        restaurant_id: Optional[int] = None,
        expected_single_table_id: Optional[int] = None,
        max_fitting_tables: Optional[int] = None,
    ) -> Tuple[List[str], Dict[str, int]]:
        if restaurant_id is not None:
            allocs = self.query(
                "SELECT ta.id, ta.reservation_id, ta.group_id, ta.offer_id, ta.table_id "
                "FROM table_allocation ta "
                "JOIN dining_table dt ON dt.id = ta.table_id "
                "WHERE ta.slot_id = %s AND dt.restaurant_id = %s",
                (slot_id, restaurant_id),
            )
            confirmed = self.query(
                "SELECT r.id, r.customer_id, r.table_id, r.guests, dt.capacity "
                "FROM reservation r "
                "JOIN dining_table dt ON dt.id = r.table_id "
                "WHERE r.slot_id = %s AND dt.restaurant_id = %s AND r.status = 'CONFIRMED'",
                (slot_id, restaurant_id),
            )
        else:
            allocs = self.query(
                "SELECT ta.id, ta.reservation_id, ta.group_id, ta.offer_id, ta.table_id "
                "FROM table_allocation ta WHERE ta.slot_id = %s",
                (slot_id,),
            )
            confirmed = self.query(
                "SELECT r.id, r.customer_id, r.table_id, r.guests, dt.capacity "
                "FROM reservation r JOIN dining_table dt ON dt.id = r.table_id "
                "WHERE r.slot_id = %s AND r.status = 'CONFIRMED'",
                (slot_id,),
            )
        violations = evaluate_slot_invariants(
            allocs,
            confirmed,
            expected_single_table_id=expected_single_table_id,
            max_fitting_tables=max_fitting_tables,
        )
        metrics = {
            "table_allocations": len(allocs),
            "confirmed_reservations": len(confirmed),
            "distinct_physical_tables": len({row[2] for row in confirmed}),
        }
        return violations, metrics

    def audit_global_db_consistency(self) -> List[str]:
        """Read-only global integrity audit across reservations, allocations, groups, and waitlist."""
        violations: List[str] = []
        checks = [
            (
                "duplicate_table_slot_allocations",
                "SELECT COUNT(*) FROM (SELECT table_id, slot_id FROM table_allocation "
                "GROUP BY table_id, slot_id HAVING COUNT(*) > 1) x",
            ),
            (
                "duplicate_member_slot_confirmed",
                "SELECT COUNT(*) FROM (SELECT customer_id, slot_id FROM reservation "
                "WHERE status = 'CONFIRMED' GROUP BY customer_id, slot_id HAVING COUNT(*) > 1) x",
            ),
            (
                "confirmed_reservations_missing_allocation",
                "SELECT COUNT(*) FROM reservation r "
                "LEFT JOIN table_allocation ta ON ta.reservation_id = r.id "
                "WHERE r.status = 'CONFIRMED' AND ta.id IS NULL",
            ),
            (
                "allocations_pointing_to_cancelled_reservation",
                "SELECT COUNT(*) FROM table_allocation ta "
                "JOIN reservation r ON r.id = ta.reservation_id WHERE r.status <> 'CONFIRMED'",
            ),
            (
                "allocations_pointing_to_closed_group",
                "SELECT COUNT(*) FROM table_allocation ta "
                "JOIN group_booking g ON g.id = ta.group_id WHERE g.status <> 'PENDING'",
            ),
            (
                "allocations_pointing_to_closed_offer",
                "SELECT COUNT(*) FROM table_allocation ta "
                "JOIN waitlist_offer o ON o.id = ta.offer_id WHERE o.status <> 'OFFERED'",
            ),
            (
                "over_capacity_confirmed_reservations",
                "SELECT COUNT(*) FROM reservation r JOIN dining_table t ON t.id = r.table_id "
                "WHERE r.status = 'CONFIRMED' AND r.guests > t.capacity",
            ),
        ]
        for name, sql in checks:
            bad = int(self.query(sql)[0][0])
            if bad > 0:
                violations.append(f"{name}: {bad} row(s)")
        return violations

    def cleanup_test_run_only(self, max_attempts: int = 3, retry_delay_sec: float = 1.0) -> Dict[str, Any]:
        """Surgically remove ONLY fixtures created by THIS run_id and verify zero residue remains.

        Retries up to `max_attempts` on transient lock/FK errors (e.g., if a timed-out stress request
        was still finishing in Erlang at teardown) while still failing loudly if any residue remains.
        """
        if self.cfg.db_readonly:
            return {
                "status": "SKIPPED_READONLY",
                "verified": True,
                "attempted_users": 0,
                "deleted_users": 0,
                "remaining_users": 0,
                "attempted_slots": 0,
                "deleted_slots": 0,
                "remaining_slots": 0,
                "remaining_restaurant_slots": 0,
                "remaining_reservations": 0,
                "remaining_command_results": 0,
                "remaining_groups": 0,
                "remaining_group_members": 0,
                "remaining_waitlist_entries": 0,
                "remaining_waitlist_offers": 0,
                "remaining_notifications": 0,
                "remaining_allocations": 0,
                "remaining_outbox_events": 0,
                "cleaned_users": 0,
                "cleaned_slots": 0,
            }

        attempts = max(1, int(max_attempts))
        last_exc: Optional[Exception] = None
        last_summary: Optional[Dict[str, Any]] = None

        for attempt in range(1, attempts + 1):
            try:
                summary = self._cleanup_once()
                summary["cleanup_attempts"] = attempt
                if summary.get("verified") is True:
                    return summary
                last_summary = summary
            except Exception as exc:
                last_exc = exc
                # Do not retry permission/auth errors (e.g., missing DELETE privilege)
                err_no = getattr(exc, "errno", None)
                if err_no in (1044, 1045, 1142, 1143):
                    raise
            if attempt < attempts:
                time.sleep(retry_delay_sec)

        if last_summary is not None:
            return last_summary
        assert last_exc is not None
        raise last_exc

    def _cleanup_once(self) -> Dict[str, Any]:
        like = f"{self.email_prefix}%"
        slot_ids = sorted(set(self.created_slots))
        conn = self.connect()
        try:
            cur = conn.cursor()
            cur.execute("SELECT id FROM app_user WHERE email LIKE %s", (like,))
            uids = sorted({int(r[0]) for r in cur.fetchall()} | set(self.created_user_ids))
            deleted_users = 0
            deleted_slots = 0
            has_outbox = False
            group_ids: List[int] = []

            if uids:
                id_csv = ",".join(str(u) for u in uids)
                cur.execute(
                    "SELECT COUNT(*) FROM information_schema.TABLES "
                    "WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'event_outbox'"
                )
                has_outbox = cur.fetchone()[0] > 0
                cur.execute(f"SELECT id FROM group_booking WHERE organizer_id IN ({id_csv})")
                group_ids = sorted({int(r[0]) for r in cur.fetchall()} | set(self.known_group_ids))
                self.known_group_ids = list(group_ids)

                if has_outbox and group_ids:
                    g_csv = ",".join(str(g) for g in group_ids)
                    cur.execute(
                        f"DELETE FROM event_outbox WHERE CAST(payload->>'$.group_id' AS UNSIGNED) IN ({g_csv})"
                    )
                cur.execute(
                    f"DELETE FROM table_allocation WHERE offer_id IN "
                    f"(SELECT id FROM waitlist_offer WHERE customer_id IN ({id_csv}))"
                )
                cur.execute(
                    f"DELETE FROM table_allocation WHERE group_id IN "
                    f"(SELECT id FROM group_booking WHERE organizer_id IN ({id_csv}))"
                )
                cur.execute(
                    f"DELETE FROM table_allocation WHERE reservation_id IN "
                    f"(SELECT id FROM reservation WHERE customer_id IN ({id_csv}))"
                )
                cur.execute(f"DELETE FROM command_result WHERE customer_id IN ({id_csv})")
                cur.execute(f"DELETE FROM waitlist_offer WHERE customer_id IN ({id_csv})")
                cur.execute(f"DELETE FROM waitlist_entry WHERE customer_id IN ({id_csv})")
                cur.execute(
                    f"DELETE FROM group_member WHERE user_id IN ({id_csv}) "
                    f"OR group_id IN (SELECT id FROM group_booking WHERE organizer_id IN ({id_csv}))"
                )
                cur.execute(f"DELETE FROM group_booking WHERE organizer_id IN ({id_csv})")
                cur.execute(f"DELETE FROM reservation WHERE customer_id IN ({id_csv})")
                cur.execute(f"DELETE FROM notification WHERE user_id IN ({id_csv})")
                cur.execute(f"DELETE FROM app_user WHERE id IN ({id_csv})")
                deleted_users = max(0, int(cur.rowcount))

            if slot_ids:
                s_csv = ",".join(str(s) for s in slot_ids)
                cur.execute(f"DELETE FROM restaurant_slot WHERE slot_id IN ({s_csv})")
                cur.execute(f"DELETE FROM dining_slot WHERE id IN ({s_csv})")
                deleted_slots = max(0, int(cur.rowcount))

            conn.commit()

            # Post-cleanup read-only verification across ALL current-run tables
            remaining_groups = 0
            remaining_group_members = 0
            remaining_waitlist_entries = 0
            remaining_waitlist_offers = 0
            remaining_notifications = 0
            remaining_allocations = 0
            remaining_outbox_events = 0

            if uids:
                id_csv = ",".join(str(u) for u in uids)
                cur.execute(
                    f"SELECT COUNT(*) FROM app_user WHERE email LIKE %s OR id IN ({id_csv})",
                    (like,),
                )
                remaining_users = int(cur.fetchone()[0])
                cur.execute(f"SELECT COUNT(*) FROM reservation WHERE customer_id IN ({id_csv})")
                remaining_reservations = int(cur.fetchone()[0])
                cur.execute(f"SELECT COUNT(*) FROM command_result WHERE customer_id IN ({id_csv})")
                remaining_command_results = int(cur.fetchone()[0])
                cur.execute(f"SELECT COUNT(*) FROM group_booking WHERE organizer_id IN ({id_csv})")
                remaining_groups = int(cur.fetchone()[0])
                cur.execute(f"SELECT COUNT(*) FROM group_member WHERE user_id IN ({id_csv})")
                remaining_group_members = int(cur.fetchone()[0])
                cur.execute(f"SELECT COUNT(*) FROM waitlist_entry WHERE customer_id IN ({id_csv})")
                remaining_waitlist_entries = int(cur.fetchone()[0])
                cur.execute(f"SELECT COUNT(*) FROM waitlist_offer WHERE customer_id IN ({id_csv})")
                remaining_waitlist_offers = int(cur.fetchone()[0])
                cur.execute(f"SELECT COUNT(*) FROM notification WHERE user_id IN ({id_csv})")
                remaining_notifications = int(cur.fetchone()[0])
                if has_outbox and group_ids:
                    g_csv = ",".join(str(g) for g in group_ids)
                    cur.execute(
                        f"SELECT COUNT(*) FROM event_outbox WHERE CAST(payload->>'$.group_id' AS UNSIGNED) IN ({g_csv})"
                    )
                    remaining_outbox_events = int(cur.fetchone()[0])
            else:
                cur.execute("SELECT COUNT(*) FROM app_user WHERE email LIKE %s", (like,))
                remaining_users = int(cur.fetchone()[0])
                remaining_reservations = 0
                remaining_command_results = 0

            if slot_ids:
                s_csv = ",".join(str(s) for s in slot_ids)
                cur.execute(f"SELECT COUNT(*) FROM dining_slot WHERE id IN ({s_csv})")
                remaining_slots = int(cur.fetchone()[0])
                cur.execute(f"SELECT COUNT(*) FROM restaurant_slot WHERE slot_id IN ({s_csv})")
                remaining_restaurant_slots = int(cur.fetchone()[0])
                cur.execute(f"SELECT COUNT(*) FROM table_allocation WHERE slot_id IN ({s_csv})")
                remaining_allocations = int(cur.fetchone()[0])
            else:
                remaining_slots = 0
                remaining_restaurant_slots = 0

            verified = (
                remaining_users == 0
                and remaining_slots == 0
                and remaining_restaurant_slots == 0
                and remaining_reservations == 0
                and remaining_command_results == 0
                and remaining_groups == 0
                and remaining_group_members == 0
                and remaining_waitlist_entries == 0
                and remaining_waitlist_offers == 0
                and remaining_notifications == 0
                and remaining_allocations == 0
                and remaining_outbox_events == 0
            )
            summary: Dict[str, Any] = {
                "status": "VERIFIED" if verified else "INCOMPLETE",
                "verified": verified,
                "attempted_users": len(uids),
                "deleted_users": deleted_users,
                "remaining_users": remaining_users,
                "attempted_slots": len(slot_ids),
                "deleted_slots": deleted_slots,
                "remaining_slots": remaining_slots,
                "remaining_restaurant_slots": remaining_restaurant_slots,
                "remaining_reservations": remaining_reservations,
                "remaining_command_results": remaining_command_results,
                "remaining_groups": remaining_groups,
                "remaining_group_members": remaining_group_members,
                "remaining_waitlist_entries": remaining_waitlist_entries,
                "remaining_waitlist_offers": remaining_waitlist_offers,
                "remaining_notifications": remaining_notifications,
                "remaining_allocations": remaining_allocations,
                "remaining_outbox_events": remaining_outbox_events,
                "cleaned_users": deleted_users,
                "cleaned_slots": deleted_slots,
            }
            if not verified:
                summary["error"] = (
                    "Residual current-run test records remain after cleanup: "
                    f"users={remaining_users}, slots={remaining_slots}, "
                    f"restaurant_slots={remaining_restaurant_slots}, "
                    f"reservations={remaining_reservations}, command_results={remaining_command_results}, "
                    f"groups={remaining_groups}, group_members={remaining_group_members}, "
                    f"waitlist_entries={remaining_waitlist_entries}, waitlist_offers={remaining_waitlist_offers}, "
                    f"notifications={remaining_notifications}, allocations={remaining_allocations}, "
                    f"outbox_events={remaining_outbox_events}"
                )
            return summary
        finally:
            conn.close()
