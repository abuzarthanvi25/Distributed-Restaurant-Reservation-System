# GatherSeat — Infrastructure & Docker Guide

**Branch:** `haroon/full-docker-integration`
**Owner:** Haroon
**Last verified:** 29 November 2026


---

## Quick Start — Run GatherSeat with Docker

**Prerequisites:** Docker Desktop installed and running, with Docker Compose v2.

From the project root, create `.env` from `.env.example` and configure the required MySQL and RabbitMQ passwords (see Section 3.1).

```bash
# First-time build and startup
docker compose up -d --build

# Confirm all four containers are healthy
docker compose ps

# Open the website: http://localhost:8080/

# Stop without deleting data
docker compose stop

# Start stopped services again
docker compose start

# View recent logs
docker compose logs --tail 60
```

**Important:** These commands use the default ports. If they are occupied, follow Section 4.2 for an isolated Docker project with alternate ports. Do not use `docker compose down -v` if you want to keep database records.

For detailed Windows/macOS instructions, troubleshooting and IntelliJ development, continue reading below.

---

## 1. Architecture

```text
Browser ──HTTP──▶ Java / Tomcat 11 (gatherseat-web :8080)
                     │                        │
            read-only│SQL                     │AMQP commands (topic)
                     ▼                        ▼
                MySQL 8.4 (:3306) ◀─── Erlang/OTP 29 (erlang-worker :8090)
                                        ▲
                                        └── RabbitMQ 4.4 (:5672)
```

- **Java (`gatherseat-web`):** Serves JSP/JS frontend, handles BCrypt session authentication (`CUSTOMER` / `MANAGER`), CSRF protection, read-only MySQL queries (restaurants, availability, My Bookings), health aggregation (`/api/health`), and RabbitMQ RPC command publishing (`amq.rabbitmq.reply-to`).
- **RabbitMQ (`rabbitmq`):** Routes restaurant commands on topic exchange `gatherseat.commands.v1` using routing key `restaurant.<restaurant_id>`.
- **Erlang (`erlang-worker`):** OTP 29 release (`gatherseat_worker`) supervising one `gw_consumer` per restaurant ID (`GATHERSEAT_RESTAURANT_IDS`), executing MySQL stored procedures (`book_table`, `cancel_booking`), replying to `reply_to`, and serving `GET /health` on port `8090`.
- **MySQL (`mysql`):** Authoritative InnoDB state, enforcing table/slot uniqueness (`uq_table_slot`), single-active-booking-per-member-per-slot (`uq_member_slot_active`), and request-ID idempotency (`command_result`).

> **Current scope note:** Ordinary bookings, cancellations, login/registration, availability search, and My Bookings are implemented and containerized. Group changes are pushed to the affected users over WebSocket (outbox, `gatherseat.events.v1`, per-user `EventEndpoint`), and the pages keep polling as a fallback. Group bookings, waiting lists, and manager dashboard tools (`staff/home.jsp`) are not yet implemented.

---

## 2. Infrastructure Files

```text
.env.example                     # Password template (copy to .env)
.gitattributes                   # Forces LF line endings on src/erlang/config/vm.args
compose.yaml                     # 4-service stack: mysql, rabbitmq, erlang-worker, gatherseat-web
requirements.txt                 # Python packages for tests and optional RabbitMQ helper
db/
  gatherseat_schema.sql          # 8 tables + uniqueness and check constraints
  booking_commands.sql           # Stored procedures: book_table, cancel_booking
  sample_data.sql                # Default seed data (users, 2 restaurants, 5 tables, 14-day slots)
  seed_demo_restaurants.sql      # Optional destructive 6-restaurant demo catalogue (IDs 1–6)
  seed_floor_layout.sql          # Optional repeatable demo floor plan (areas, table shapes and placements)
  seed_floor_demo.sql            # Optional removable demo: many tables, 3-4 areas and a layout for restaurants 1 and 2
  remove_floor_demo.sql          # Undoes seed_floor_demo.sql (back to the plain seed data)
  migrations/                    # Incremental SQL scripts for pre-existing volumes only
messaging/
  contract.json                  # Command and reply JSON contract
  setup_rabbitmq.py              # Optional helper to pre-declare exchanges and queues 1–2
src/erlang/
  Dockerfile                     # Multi-stage OTP 29 build + Debian runtime
  config/vm.args                 # Erlang VM flags (must stay LF)
src/gatherseat-web/
  Dockerfile                     # Multi-stage Maven (Java 21) build + Tomcat 11 runtime
  .dockerignore
tests/
  test_booking_rules.py          # MySQL stored procedure & concurrency suite
  test_concurrent_booking.py     # 2-thread race test (requires manual slot 101)
  test_rabbitmq_routing.py       # Broker routing test (requires no active consumers)
```

---

## 3. First-Time Docker Setup (Windows & macOS)

Only **Docker Desktop** (with Docker Compose v2) is required to run the full stack. Standalone MySQL, RabbitMQ, Java/Maven, and Erlang installations are not needed.

### 3.1 Create `.env`

From the repository root, create `.env` if it does not already exist and set distinct local passwords. **Never overwrite an existing `.env` or commit `.env` to Git.**

**Windows (PowerShell):**

```powershell
if (!(Test-Path .env)) { Copy-Item .env.example .env }
notepad .env
```

**macOS (Terminal):**

```bash
[ -f .env ] || cp .env.example .env
open -e .env
```

Required variables in `.env`:

```dotenv
GATHERSEAT_DB_PASSWORD=your_mysql_application_password
GATHERSEAT_DB_ROOT_PASSWORD=your_mysql_root_password
GATHERSEAT_AMQP_PASSWORD=your_rabbitmq_password
```

### 3.2 Build, Start, Stop, Restart, and Logs

Run all commands from the repository root:

```bash
# Build images and start all 4 services in the background
docker compose up -d --build

# Check container status and health
docker compose ps

# Follow logs (all services, or specific services)
docker compose logs -f
docker compose logs --tail 60 mysql rabbitmq erlang-worker gatherseat-web

# Stop running containers without deleting them or their volumes
docker compose stop

# Start already-created, stopped containers
docker compose start

# Restart existing running containers
docker compose restart

# Stop and remove containers + network (keeps named volumes mysql_data and rabbitmq_data)
docker compose down
```

---

## 4. Ports, Connections, and Isolated Testing

### 4.1 Default Ports

| Service | Host Address (Windows / macOS) | Compose Internal Address | Override Env Var |
|---|---|---|---|
| `mysql` | `127.0.0.1:3307` | `mysql:3306` | `GATHERSEAT_MYSQL_HOST_PORT` |
| `rabbitmq` (AMQP) | `127.0.0.1:5672` | `rabbitmq:5672` | `GATHERSEAT_AMQP_HOST_PORT` |
| `rabbitmq` (Management UI) | `http://localhost:15672` | `http://rabbitmq:15672` | `GATHERSEAT_AMQP_MGMT_HOST_PORT` |
| `erlang-worker` (`/health`) | `http://localhost:8090/health` | `http://erlang-worker:8090/health` | `GATHERSEAT_HEALTH_HOST_PORT` |
| `gatherseat-web` (Tomcat 11) | `http://localhost:8080/` | `gatherseat-web:8080` | `GATHERSEAT_WEB_HOST_PORT` |

### 4.2 Isolated Testing with Alternate Host Ports

If standalone containers (such as `gatherseat-mysql` or `gatherseat-rabbitmq`) or another stack already occupy the default ports, run Compose under a separate project name (`-p`) with non-conflicting host port overrides. Compose automatically creates separate volumes and a separate network for that project:

**Windows (PowerShell):**

```powershell
$env:GATHERSEAT_MYSQL_HOST_PORT = "3308"
$env:GATHERSEAT_AMQP_HOST_PORT = "5673"
$env:GATHERSEAT_AMQP_MGMT_HOST_PORT = "15673"
$env:GATHERSEAT_HEALTH_HOST_PORT = "8091"
$env:GATHERSEAT_WEB_HOST_PORT = "8081"
docker compose -p gatherseat-it up -d --build
```

**macOS / bash:**

```bash
GATHERSEAT_MYSQL_HOST_PORT=3308 \
GATHERSEAT_AMQP_HOST_PORT=5673 \
GATHERSEAT_AMQP_MGMT_HOST_PORT=15673 \
GATHERSEAT_HEALTH_HOST_PORT=8091 \
GATHERSEAT_WEB_HOST_PORT=8081 \
docker compose -p gatherseat-it up -d --build
```

Manage the isolated `gatherseat-it` project using `-p gatherseat-it` (without `-v` when preserving data):

```bash
docker compose -p gatherseat-it ps
docker compose -p gatherseat-it logs --tail 60 mysql rabbitmq erlang-worker gatherseat-web
docker compose -p gatherseat-it stop
docker compose -p gatherseat-it start
docker compose -p gatherseat-it down
```

---

## 5. Database Persistence and Volume Safety

- Named volumes `mysql_data` and `rabbitmq_data` persist across `docker compose stop`, `docker compose restart`, and `docker compose down`.
- **Never run `docker compose down -v` on data you want to keep.** The `-v` flag permanently deletes `mysql_data` and `rabbitmq_data`.
- MySQL's `/docker-entrypoint-initdb.d/` scripts (`01_schema.sql`, `02_commands.sql`, `03_seed.sql`) run **only once** when `mysql_data` is created empty. Updating `.sql` files or changing `.env` passwords does not modify an already-initialized volume.

---

## 6. Verifying `/api/health`

Once `docker compose ps` shows all four services as `healthy`:

- Open `http://localhost:8080/api/health` in a browser, or run:

```bash
curl -s http://localhost:8080/api/health
```

Expected response (`HTTP 200`):
- `data.status`: `"UP"`
- `data.database.up`: `true`
- `data.erlang.reachable`: `true`
- `data.erlang.status`: `"UP"` (with per-restaurant consumer details for `1..6`)

Other states:
- `DEGRADED` (`HTTP 200`): MySQL is up, but `erlang-worker` is unreachable or not all consumers are connected.
- `DOWN` (`HTTP 503`): MySQL is unreachable.

---

## 7. Erlang `vm.args` Line-Ending Protection (CRLF vs LF)

On Windows, Git's `core.autocrlf` setting can check out `src/erlang/config/vm.args` with CRLF (`\r\n`) line endings. Inside the Linux container, `relx` / `erl` fails to parse `vm.args` with trailing `\r`, causing `erlang-worker` to crash on startup.

This is fixed and protected in two ways:
1. `src/erlang/config/vm.args` uses LF (`\n`) line endings.
2. `.gitattributes` enforces `src/erlang/config/vm.args text eol=lf` so Windows checkouts preserve LF.

If you ever see `erlang-worker` failing to boot after editing `vm.args`, verify it has LF line endings and rebuild with `docker compose up -d --build erlang-worker`.

---

## 8. Local IntelliJ / Tomcat Development (Abuzar)

You can run `gatherseat-web` directly from IntelliJ / local Tomcat while Docker provides the backing services:

1. Start only the backing services:
   ```bash
   docker compose up -d mysql rabbitmq erlang-worker
   ```
2. In IntelliJ's Tomcat Run Configuration, set the two required environment variables:
   - `GATHERSEAT_DB_PASSWORD=<value from .env>`
   - `GATHERSEAT_AMQP_PASSWORD=<value from .env>`
3. Leave the optional connection overrides unset — Java defaults to:
   - `GATHERSEAT_DB_URL`: `jdbc:mysql://127.0.0.1:3307/gatherseat` (`Database.java`)
   - `GATHERSEAT_DB_USER`: `gatherseat` (`Database.java`)
   - `GATHERSEAT_AMQP_HOST`: `127.0.0.1` (`CommandPublisher.java`)
   - `GATHERSEAT_AMQP_PORT`: `5672` (`CommandPublisher.java`)
   - `GATHERSEAT_AMQP_USER`: `gatherseat` (`CommandPublisher.java`)
   - `GATHERSEAT_ERLANG_HEALTH_URL`: `http://127.0.0.1:8090/health` (`ErlangHealthClient.java`)

---

## 9. RabbitMQ Setup (`messaging/setup_rabbitmq.py`)

**`messaging/setup_rabbitmq.py` is not required for normal Docker Compose operation.**

When `erlang-worker` starts, `gw_consumer.erl` automatically declares:
- Topic exchange `gatherseat.commands.v1` (`durable = true`)
- Durable queue `gatherseat.restaurant.<id>` for every ID in `GATHERSEAT_RESTAURANT_IDS` (`1,2,3,4,5,6` in `compose.yaml`)
- Binding `restaurant.<id>` from `gatherseat.commands.v1` to `gatherseat.restaurant.<id>`

`messaging/setup_rabbitmq.py` is only needed as an optional standalone helper if you want to pre-declare queues `1` and `2` (or `gatherseat.events.v1`) when `erlang-worker` is not running—for example, before running `tests/test_rabbitmq_routing.py`.

---

## 10. Database Schema, Authentication, and Booking Procedures

### 10.1 Schema and Seed Data

- **`db/gatherseat_schema.sql`** creates 8 InnoDB tables:
  `app_user` (includes `password_hash` and `role`), `restaurant`, `dining_table`, `dining_slot`, `restaurant_slot`, `reservation` (includes generated `active_flag` and `uq_member_slot_active`), `table_allocation` (`uq_table_slot`), and `command_result`.
- **`db/sample_data.sql`** seeds:
  - 3 users (`customer1@gatherseat.test`, `customer2@gatherseat.test`, `manager@gatherseat.test`; BCrypt cost 12)
  - 2 restaurants (`1` GatherSeat Pisa, `2` GatherSeat London)
  - 5 dining tables (Pisa: capacities `2, 4, 6, 2`; London: capacity `4`)
  - 2 fixed slots (`2026-12-01`) plus 14 days of lunch (`12:00–14:00`) and dinner (`19:00–21:00`, `21:00–23:00`) slots across both restaurants.
- **`db/seed_demo_restaurants.sql`** (optional, **not** part of Compose init): destructively replaces bookings and the catalogue with 6 demo restaurants (IDs `1–6`) and 14 days of slots. Do not run it if you plan to run `tests/test_booking_rules.py`, which checks for `sample_data.sql`'s Pisa capacities `[2, 2, 4, 6]`.
- **Floor plan (migration `007_floor_plan.sql`).** `dining_area` names the parts of a restaurant (main hall, terrace, patio, private room, bar). `dining_table` gains `area_id`, `shape`, `placement` (window, booth, bar, outdoor, private) and a grid position and size (`pos_col`, `pos_row`, `width`, `height`; `width = 0` means "not laid out", and the web app places such tables on a grid itself). The booking procedures do not read these display columns. The migration is re-runnable, puts existing tables into a "Main Hall", and is part of the Compose init (`05_floor_plan.sql`). `db/seed_floor_layout.sql` is an optional, repeatable demo layout that changes no capacity or table number. `db/seed_floor_demo.sql` is a richer, removable demo for restaurants 1 and 2: it adds tables numbered 101 and up (so Pisa seats up to 10 and London up to 8) plus areas and a hand-made layout, which is why `tests/test_booking_rules.py` fails while it is loaded. `db/remove_floor_demo.sql` removes the demo tables that have no bookings and resets the display columns, returning to the plain seed data.
- **`GET /api/floor?restaurantId=&slotId=&guests=`** (customers only) returns the areas and tables of a restaurant for one upcoming slot. Each table is `FREE`, `TOO_SMALL`, `TAKEN` or `YOURS`, using the same `table_allocation` rule the booking procedures use, and `suggestedTableId` is the table a booking would get now. It is advisory and read-only. The booking summary shows the table a booking would get and a "Choose a table" button that opens a large, screen-fitting table map (area tabs, a dark room with table cards that state seats, placement and status in words, chairs on the long sides). The group API (`/api/groups`) also returns the table held for a group (`table`: number, seats, area, placement), and the group page shows it to every member with a "See the table" button that opens the same map read-only with that table pointed out. Tapping a free table chooses it ("Your choice: Table 101 ...", with "Let us choose" to undo), and the booking or group hold then asks for that table; My bookings and the Groups list show each booking's table, and My bookings has a read-only "See the table" map.
- **Chosen table (migration `008_table_choice.sql`).** `book_table_at` and `group_create_at` are `book_table` / `group_create` with one more argument, `p_table_id`. `NULL` keeps the old behaviour (smallest free table that fits) and the old request fingerprint, so stored results still answer retries. A table id is used only if it belongs to the restaurant, seats the party and is free in the slot; otherwise the result is `TABLE_UNSUITABLE` or `TABLE_TAKEN`. `book_table` and `group_create` keep their signatures and call the new procedures with `NULL`. The worker calls the new procedures; the `book` and `group_create` commands take an optional `table_id` (see `messaging/contract.json`), and `POST /api/bookings` / `POST /api/groups` take an optional `tableId`. A `TABLE_TAKEN` or `TABLE_UNSUITABLE` answer (409) keeps the booking panel open, reloads the map and asks the customer to pick again. Compose init: `05_table_choice.sql`.
- **`db/migrations/` (`001`, `002`, `003`)**: Only for **pre-existing** MySQL volumes created before the schema updates. **Do not** run them on a fresh Compose volume (the schema and procedures are already up to date).

### 10.2 Authentication and Roles

- `AuthService` hashes and verifies passwords with BCrypt (cost 12) against `app_user.password_hash`.
- `LoginServlet` (`POST /login`) and `RegisterServlet` (`POST /register`) establish the server-side `HttpSession` and rotate the session ID and CSRF token.
- `AuthFilter` (`AccessPolicy`) enforces `CUSTOMER` access for `/restaurants.jsp`, `/my-bookings.jsp`, `/api/restaurants`, `/api/availability`, `/api/floor`, `/api/my-bookings`, `/api/bookings*`, and `MANAGER` access for `/staff/*` and `/api/staff/*`. `CsrfFilter` validates `X-CSRF-Token` / `csrf` on all non-GET requests.

### 10.3 Stored Procedures (`db/booking_commands.sql`)

```sql
CALL book_table(p_request_id, p_customer_id, p_restaurant_id, p_slot_id, p_guests);
CALL book_table_at(p_request_id, p_customer_id, p_restaurant_id, p_slot_id, p_guests, p_table_id);  -- 008; NULL table = book_table
CALL cancel_booking(p_reservation_id, p_customer_id);
```

- **`book_table`**: Locks `app_user` (`role = 'CUSTOMER'`), `command_result`, and `restaurant_slot` in fixed order; enforces future offered slot, one active booking per member per slot across all restaurants, and smallest-fitting free table selection; returns JSON (`CONFIRMED`, `NO_TABLE`, `MEMBER_SLOT_CONFLICT`, or `SLOT_UNAVAILABLE`). Replaying an identical `request_id` returns the stored JSON result; reusing a `request_id` with different parameters signals `SQLSTATE 45000`. Business refusals roll back cleanly without writing `command_result`.
- **`cancel_booking`**: Locks the `reservation` row matching `(p_reservation_id, p_customer_id)`, sets `status = 'CANCELLED'`, removes the `table_allocation` row, and returns `'CANCELLED'` or `'ALREADY_CANCELLED'` (or signals `45000` if not found / not owned). Note: `cancel_booking` does not write to `command_result`; idempotency on retry relies on `'ALREADY_CANCELLED'`.

---

## 11. Verified Status — 29 November 2026

Verified on Windows (`haroon/full-docker-integration`):
- **MySQL 8.4** container healthy with initialized schema, procedures, and seed data.
- **RabbitMQ 4.4** container healthy; `erlang-worker` automatically declared `gatherseat.commands.v1` and queues `gatherseat.restaurant.1..6`.
- **Erlang/OTP 29** worker (`erlang-worker`) healthy on port `8090`.
- **Java / Tomcat 11** (`gatherseat-web`) healthy on port `8080`.
- `GET /api/health` returned `status: "UP"`, `database.up: true`, `erlang.reachable: true`.
- Customer login, restaurant listing, and reservation display verified end-to-end.
- Full stack stopped and restarted cleanly with all four services returning to `healthy`.

Not yet verified in this run:
- macOS full-stack Docker run.
- Live booking creation and cancellation mutations through the browser UI.
- WebSocket delivery in the containerized stack: group events reach browsers through the outbox, the events exchange and `EventEndpoint` (see `documentation/GROUP_EVENTS.md`). Waiting-list events are not published yet.
- `tests/test_booking_rules.py`, `tests/test_concurrent_booking.py`, and `gw_crash_recovery_tests` against the 4-service Compose stack.
- Group bookings, waiting lists, and manager dashboard tools (not yet implemented).

---

## 12. Troubleshooting

| Symptom | Cause | Resolution |
|---|---|---|
| `erlang-worker` exits or stays unhealthy | CRLF in `src/erlang/config/vm.args`, or MySQL/RabbitMQ credentials mismatch | Verify `vm.args` uses LF (`.gitattributes` enforces `eol=lf`), inspect `docker compose logs --tail 60 erlang-worker`, and rebuild `docker compose up -d --build erlang-worker`. |
| `mysql` or `gatherseat-web` fails auth | `.env` password changed after `mysql_data` was already initialized | Restore the original password in `.env` used when `mysql_data` was created, or use a separate Compose project (`-p`) for a fresh volume. |
| Port already allocated (`3307`, `5672`, `15672`, `8090`, `8080`) | Standalone containers (`gatherseat-mysql`, `gatherseat-rabbitmq`) or local Tomcat running | Do **not** delete existing containers/volumes. Use `-p <project>` with `GATHERSEAT_*_HOST_PORT` overrides (Section 4.2), or stop local Tomcat when running `gatherseat-web` in Docker. |
| Missing tables or seed data | Volume was initialized earlier without current schema/seed, or `seed_demo_restaurants.sql` replaced data | Inspect tables with `docker compose exec mysql mysql -u gatherseat -p gatherseat -e "SHOW TABLES;"`. Apply only needed migrations on old volumes, or start a fresh isolated `-p` project. |
| `gatherseat-web` unhealthy (`/api/health` returns 503) | MySQL is down or unreachable from `gatherseat-web` | Check `docker compose ps` and `docker compose logs --tail 60 mysql gatherseat-web`. |
| `tests/test_rabbitmq_routing.py` fails with non-empty queue | `erlang-worker` is running and consuming from `gatherseat.restaurant.1..2` | Stop `erlang-worker` before running the standalone routing test, then start it again afterward. |
