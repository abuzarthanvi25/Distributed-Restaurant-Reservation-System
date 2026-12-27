# GatherSeat — Distributed System Testing & Verification Guide

This guide documents how to reproduce end-to-end distributed verification, concurrency stress testing (10 / 25 / 50 / 100 simultaneous requests), idempotency checks, and opt-in fault-recovery demonstrations against the 5-server University of Pisa deployment without disturbing existing database records.

---

## 1. Explicit Testing Profiles (`local` vs. `university`)

To prevent accidental cross-environment connections, `tests.distributed.runner` **requires** `--profile local` or `--profile university` (or `GATHERSEAT_TEST_PROFILE`), uses separate password environment variables per profile, and refuses cross-profile host overrides (`local` blocks `10.2.1.*`; `university` blocks `127.0.0.1`/`localhost`).

| Setting | `--profile local` (Unchanged Local Docker) | `--profile university` (5 Deployed Ubuntu Servers) |
|---|---|---|
| **Java / Tomcat** | `http://127.0.0.1:8080` | `http://10.2.1.30:8080` |
| **MySQL** | `127.0.0.1:3307`, db `gatherseat`, user `gatherseat` | `10.2.1.29:3306`, db `gatherseat`, user `gatherseat_app` |
| **RabbitMQ** | `127.0.0.1:5672`, user `gatherseat`, vhost `/` | `10.2.1.28:5672`, user `gatherseat_app`, vhost `gatherseat` |
| **Erlang Node A** | `http://127.0.0.1:8090/health` (restaurants `1–3`) | `http://10.2.1.31:8090/health` (restaurants `1–3`) |
| **Erlang Node B** | `http://127.0.0.1:8090/health` (restaurants `4–6`) | `http://10.2.1.32:8090/health` (restaurants `4–6`) |
| **Password Env Vars** | `GATHERSEAT_DB_PASSWORD`, `GATHERSEAT_AMQP_PASSWORD` | `GATHERSEAT_UNIPI_DB_PASSWORD`, `GATHERSEAT_UNIPI_AMQP_PASSWORD` |
| **Default Concurrency** | `[10, 25, 50, 100]` | **`[2]`** (only 2 concurrent booking requests by default!) |
| **Larger Stress (`> 2`)** | Allowed by default | **Requires explicit `--allow-large-stress`** |
| **Fault Injection (`T5,T6,T7,T9`)** | **Requires explicit `--allow-fault-injection`** | **Requires explicit `--allow-fault-injection`** |
| **DB SSH Tunnel Mode** | Refused (`local` already uses `127.0.0.1:3307`) | Opt-in `--db-ssh-tunnel` → `127.0.0.1:13306` (refuses `3306`/`3307`; keeps web/AMQP/Erlang on `10.2.1.x`) |
| **Read-Only Audit Mode (`T8`)** | Optional `--db-readonly` | Opt-in `--db-readonly` → `gatherseat_ro` + `GATHERSEAT_UNIPI_DB_RO_PASSWORD`; refuses any non-`T8` test |

### University MySQL Over SSH Tunnel & Least-Privilege Read-Only Account

Because university MySQL (`10.2.1.29:3306`) restricts `'gatherseat_app'@'10.2.1.%'` to the server subnet, a workstation connected over OpenVPN receives `ERROR 1130` directly, and connecting through `ssh -N -L 13306:127.0.0.1:3306 root@10.2.1.29` arrives at MySQL from `127.0.0.1`.

- Use `--profile university --db-ssh-tunnel --db-readonly --tests T8` with a dedicated loopback-only read-only MySQL account (`'gatherseat_ro'@'127.0.0.1'` with `GRANT SELECT ON gatherseat.*` only) and its own `GATHERSEAT_UNIPI_DB_RO_PASSWORD` environment variable.
- Keep `'gatherseat_app'@'10.2.1.%'` restricted to the server subnet.

---

## 2. Test Layers: Database-Only vs. Full Distributed E2E

| Test Suite | Layer Tested | Requires Live Tomcat + RabbitMQ + Erlang? | Notes |
|---|---|---|---|
| `tests/test_booking_rules.py`, `test_table_choice.py`, `test_group_bookings.py` (SQL), `test_group_events.py`, `test_waitlist_bookings.py` | **Database-only** (direct MySQL `CALL ...`) | No (MySQL only) | Validates stored procedures, lock hierarchy, outbox triggers, and SQL race safety. |
| `tests/test_rabbitmq_routing.py` | **Broker-only** (pre-consumer routing) | RabbitMQ only (no active consumers!) | Do **not** run against live production queues with active Erlang consumers. |
| `tests/test_waitlist_worker.py`, `test_group_bookings.GroupBrokerRoundTrip` | **Broker → Erlang → MySQL** | RabbitMQ + Erlang + MySQL | Tests Erlang dispatch, group recovery, and waitlist sweeper without Tomcat. |
| **`tests/distributed/runner.py`** *(New)* | **Full Distributed E2E** (HTTP/CSRF → Java/Tomcat → RabbitMQ → Erlang Node A & B → MySQL) | **Yes (all 5 servers)** | Tests real authenticated sessions (`JSESSIONID` + `X-CSRF-Token`), 10/25/50/100 stress tiers, physical table invariants, group E2E, broker waitlist E2E, and opt-in fault recovery. |

> **Waitlist boundary note:** The Java web layer currently does not expose a waitlist HTTP servlet; therefore `T10B` tests waitlist joins, FIFO promotion on HTTP cancellation, Erlang `gw_waitlist_recovery` deadline expiry, and offer acceptance through **RabbitMQ → Erlang → MySQL**, matching the actual implemented architecture.

---

## 3. Physical Allocation Invariant Rule (No False Double-Booking Claims)

A restaurant can legitimately confirm multiple reservations in the same dining slot when it has multiple free tables (for example, restaurant 4 in Milan has 4 tables: capacities `2, 4, 4, 6`). The test runner **never** assumes `confirmed > 1` is a double-booking. Instead:
- For **single-table contention (`T2A`, `T3`)**, requests pass an explicit `tableId` (`book_table_at`, migration 008) and assert **exactly 1** `CONFIRMED` reservation and **exactly 1** `table_allocation` row for `(table_id, slot_id)`.
- For **whole-restaurant contention (`T2B`)**, requests omit `tableId` and assert that exactly $K$ fitting tables confirm on **$K$ distinct physical `table_id`s** (`COUNT(*) == COUNT(DISTINCT table_id)`).
- Across **all restaurants and both Erlang nodes (`T2C`, `T8`)**, the suite asserts zero duplicate `(table_id, slot_id)` allocations, zero customers with >1 active `CONFIRMED` reservation in the same slot, zero orphaned allocations, and zero over-capacity bookings.

---

## 4. Safe Execution Plan & Commands

All test accounts (`dist-test-<run_id>-*@example.test`) and far-future slots (`+400` days) are isolated per run and **surgically deleted** at teardown. Pre-existing university database records are snapshotted before the run and verified unchanged afterward.

### Step 0 — Dry Run Each Environment Separately (Windows PowerShell, Zero Server Contact)

```powershell
# Local Docker profile dry-run
.\.venv\Scripts\python.exe -m tests.distributed.runner --profile local --suite safe --dry-run

# University 5-server profile dry-run (starts safely with 2 concurrent requests)
.\.venv\Scripts\python.exe -m tests.distributed.runner --profile university --suite safe --dry-run
```

### Step 1 — Non-Disruptive Safe University Run (`T1, T2, T3 [N=2], T4, T8, T10`)

Runs with **only 2 concurrent booking requests** and **zero service stops/restarts**:

```powershell
$env:GATHERSEAT_UNIPI_DB_PASSWORD = "<university_mysql_gatherseat_app_password>"
$env:GATHERSEAT_UNIPI_AMQP_PASSWORD = "<university_rabbitmq_gatherseat_app_password>"

.\.venv\Scripts\python.exe -m tests.distributed.runner `
  --profile university `
  --suite safe `
  --report-md reports/unipi_safe_report.md `
  --report-json reports/unipi_safe_report.json
```

### Step 2 — Larger Stress Tiers on University (`10, 25, 50, 100`, Explicit Approval Required)

```powershell
.\.venv\Scripts\python.exe -m tests.distributed.runner `
  --profile university `
  --tests T3 `
  --tiers 10,25,50,100 `
  --allow-large-stress `
  --report-md reports/unipi_stress_report.md `
  --report-json reports/unipi_stress_report.json
```

### Step 3 — Opt-In Fault-Recovery Suite (`T5, T6, T7, T8, T9`) — Manual Operator Mode

Requires explicit `--allow-fault-injection`. With `--manual-faults`, the runner prints the exact SSH command for each fault step and pauses until you execute it and press `Enter`:

```powershell
.\.venv\Scripts\python.exe -m tests.distributed.runner `
  --profile university `
  --suite fault `
  --allow-fault-injection `
  --manual-faults `
  --report-md reports/unipi_fault_report.md `
  --report-json reports/unipi_fault_report.json
```

---

## 5. Scenario Expectations & Honest Failover Boundaries

| ID | Scenario | Expected Result & Key Assertions |
|---|---|---|
| **T1** | Dual-Node E2E | `/api/health` + Node A/B `:8090/health` `UP`; HTTP register → book → My Bookings → cancel succeeds on both Node A (rest 1) and Node B (rest 4). |
| **T2** | Concurrency & Cross-Node | 2A: 10 racers for 1 physical table → `1` confirmed, `9` refused. 2B: Multi-table rest → `K` distinct physical tables confirmed. 2C: Same customer racing Node A vs Node B → `1` confirmed, `1` `MEMBER_SLOT_CONFLICT`. |
| **T3** | 10 / 25 / 50 / 100 Stress | Alternating Node A & Node B: across every tier `10, 25, 50, 100`, DB `confirmed_reservations == 1`, `table_allocations == 1`, `0` 5xx errors, `0` duplicate allocations. |
| **T4** | Idempotency | 5x sequential replay + 10x concurrent replay of same `requestId` → identical `reservationId` & 1 DB row; tampered guests with same `requestId` → `409 REJECTED`; repeat cancel → `ALREADY_CANCELLED`. |
| **T5** | Consumer Crash (OTP) | Killing `gw_consumer_1` on Node A increments `workers.restarts_total`, records dead PID, and resumes `201 CONFIRMED` bookings automatically. |
| **T6** | Node A Offline (Isolation) | Stopping Node A leaves Node B **fully operational** (`201 CONFIRMED` on rest 4); rest 1 returns `202 UNKNOWN` and buffers durably in `gatherseat.restaurant.1`. **No automatic cross-node failover is claimed** (partitioned queues without `x-single-active-consumer`). |
| **T7** | Node A Restart Recovery | Starting Node A drains `gatherseat.restaurant.1` to `0`; replaying the exact same `requestId` returns `201 CONFIRMED` with the single stored reservation (zero duplicate processing). |
| **T8** | DB Consistency Audit | `0` duplicate `(table_id, slot_id)`, `0` duplicate `(customer_id, slot_id)`, 1:1 `CONFIRMED`↔`table_allocation`, `0` leaked holds, pre-existing university counts unchanged. |
| **T9** | RabbitMQ Outage & Reconnect | Stopping RabbitMQ yields clean HTTP `503` (0 partial DB rows); restarting RabbitMQ triggers automatic reconnect in Node A, Node B (consumers + outbox), and Java `CommandPublisher`, restoring `201 CONFIRMED` on both nodes. |
| **T10** | Group & Waitlist Concurrency | 10A: Group hold blocks 5 competing HTTP bookings; concurrent invitee accepts auto-confirm; shared visibility in My Bookings with `canCancel=false` and `404` on non-owner cancel. 10B: HTTP cancel promotes FIFO waiter 0; Erlang sweeper expires overdue offer and promotes waiter 1; `waitlist_respond(accept)` converts allocation atomically. |

---

## 6. Scaling Analysis: Extending from 2 Erlang Nodes to 3 Erlang Nodes (Design Only — Not Implemented)

If the professor requests **3 Erlang nodes** (for example, adding a 3rd Erlang VM or co-locating Node C), the exact changes needed depend on which topology is desired:

### Option A — 3 Partitioned Independent Nodes (Zero Code Changes Required)
- **Partitioning:**
  - Node A: `GATHERSEAT_RESTAURANT_IDS=1,2`
  - Node B: `GATHERSEAT_RESTAURANT_IDS=3,4`
  - Node C: `GATHERSEAT_RESTAURANT_IDS=5,6`
- **Why it works today:** `gw_consumer`, `gw_outbox` (`WHERE restaurant_id IN (...) FOR UPDATE SKIP LOCKED`), `gw_group_recovery`, and `gw_waitlist_recovery` all scope strictly to `GATHERSEAT_RESTAURANT_IDS`, and MySQL enforces cross-node member/table invariants authoritatively.
- **Only operational/config changes needed:**
  1. Provision a 3rd Erlang worker host (or service instance on an alternate `GATHERSEAT_HEALTH_PORT` if co-located) with `/etc/gatherseat/worker.env` (`GATHERSEAT_RESTAURANT_IDS=5,6`).
  2. Grant MySQL `'gatherseat'@'<NODE_C_IP>'` privileges (`SELECT, INSERT, UPDATE, DELETE, EXECUTE` on `gatherseat.*`).
  3. Update `healthcheck-cluster.sh --worker-urls` and `tests/distributed/config.py` to include Node C's health URL & restaurant list.
  4. *(Recommended Java enhancement — Abuzar):* Extend `ErlangHealthClient.java` to accept comma-separated `GATHERSEAT_ERLANG_HEALTH_URLS` so `GET /api/health` aggregates all 3 Erlang nodes instead of polling only Node A.

### Option B — 3 Nodes with True Active/Standby Failover Across Nodes (Requires Code Changes)
If the professor specifically wants **Node B or Node C to automatically take over Node A's restaurants (`1,2`) when Node A dies**, these code changes are required first:
1. **RabbitMQ Single Active Consumer (`src/erlang/src/consumer/gw_consumer.erl` — Mohamed):**
   - Pass `arguments = [{<<"x-single-active-consumer">>, bool, true}]` in `#'queue.declare'{}` (note: existing classic durable queues must be re-declared cleanly because RabbitMQ rejects argument changes on existing queues!).
   - Configure each node to subscribe to both its primary restaurants and its backup partner's restaurants (ring topology: Node A = `1,2` + backup `5,6`; Node B = `3,4` + backup `1,2`; Node C = `5,6` + backup `3,4`).
2. **Erlang Node Identity & Distribution (optional, if Erlang clustering is desired):**
   - Replace static `-sname gatherseat_worker` in `src/erlang/config/vm.args` with per-node names (`-name gatherseat_a@10.2.1.31`, etc.) and a secret cookie if cross-node BEAM `nodes()` visibility in `/health` is desired.
3. **Outbox & Recovery Coordination (`gw_outbox.erl`, `gw_group_recovery.erl`, `gw_waitlist_recovery.erl`):**
   - `gw_outbox` (`FOR UPDATE SKIP LOCKED`) and `gw_waitlist_recovery` (atomic SQL lock/recheck) are already multi-node safe; `gw_group_recovery` is SQL-safe under overlap though multiple nodes scanning the same restaurant will emit redundant harmless `group_expire` checks unless leader-scoped.
4. **Java Multi-Node Health Aggregation (`ErlangHealthClient.java` + `HealthServlet.java` — Abuzar):**
   - Poll all 3 Erlang `/health` endpoints and compute cluster-level `UP` / `DEGRADED` / `DOWN` status across all configured worker nodes.
