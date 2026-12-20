# GatherSeat Erlang worker

An OTP application that consumes `cancel` commands from the restaurant queues in RabbitMQ, calls the MySQL
procedure `cancel_booking`, replies to the web app, and reports its own status on `GET /health`.
It replaces the earlier local demo worker.

## Folder structure

```
src/erlang/
├── Dockerfile            build (rebar3 release) and runtime image; `--target test` runs the tests
├── rebar.config          dependencies (amqp_client, mysql), release and profiles
├── rebar.lock            pinned dependency versions
├── config/vm.args        Erlang VM flags (node name)
├── src/
│   ├── gatherseat_worker.erl     MAIN FILE: application + top supervisor, wires every component
│   ├── gatherseat_worker.app.src application resource file
│   ├── config/   gw_config           environment-based configuration
│   ├── restarts/ gw_restart_log      records consumer crashes (count and dead pids)
│   ├── consumer/ gw_consumer_sup     one supervised consumer per restaurant queue
│   │             gw_consumer         the consumer: RabbitMQ in, MySQL, reply out, reconnect
│   ├── dispatch/ gw_dispatch         decodes a message once and routes it by `operation`
│   ├── cancel/   gw_cancel           pure handling of the `cancel` command
│   ├── booking/  gw_booking          pure handling of the `book` command
│   ├── db/       gw_db               MySQL access (stored procedures)
│   └── health/   gw_health           status report (workers, nodes, connections, restarts)
│                 gw_health_http      tiny HTTP server for GET /health
└── test/         eunit tests
```

`gatherseat_worker.erl` is the single source of truth: it is the only module that starts components. Each
component exposes a `child_spec/0` (or plain functions) and never starts another component itself.

Supervision tree:

```
gatherseat_worker (rest_for_one)
 ├─ gw_restart_log
 ├─ gw_consumer_sup (one_for_one) ── gw_consumer, one per restaurant id (permanent)
 └─ gw_health_http
```

`gw_restart_log` is started first because it must outlive the consumers it watches. If it ever restarts
(`rest_for_one`), the consumers restart too and register with it again.

## Behaviour
- `prefetch 1`, manual acknowledgement **after** the database call and the reply.
- Commands: `cancel` and `book`, routed by `gw_dispatch`. Each queue belongs to one restaurant, so a command whose
  `restaurant_id` is another restaurant's is `REJECTED` before anything runs.
- Replies to `cancel`: `CANCELLED`, `ALREADY_CANCELLED` (the procedure is idempotent).
- Replies to `book` (the answer of the `book_table` procedure): `CONFIRMED` (with `reservation_id` and `table_id`),
  `NO_TABLE`, `MEMBER_SLOT_CONFLICT` (the customer already has a booking in that slot), `SLOT_UNAVAILABLE` (the
  restaurant does not offer the slot, or it already started) and `CONFLICT` (a duplicate-key race that lost). A
  repeated request id returns the stored result, so a booking is never made twice.
- Replies to both: `REJECTED` (bad or missing fields, malformed JSON, reused request id, wrong restaurant queue) and
  `UNSUPPORTED` (any other operation).
- Any other database error: no reply, no ack, the message goes back to the queue after 1.5 s and is retried. The
  web app meanwhile sees a timeout, which it reports as an unknown outcome.
- The worker declares its own durable topic exchange, queues and bindings when it connects.

## Restart behaviour
- A consumer that crashes is restarted by `gw_consumer_sup`, resubscribes to its queue, and the other
  consumers are untouched (up to 10 restarts in 10 seconds, then the supervisor escalates).
- A consumer whose RabbitMQ channel or MySQL connection dies stays alive and reconnects after 2 s.
- If a consumer dies after the database commit but before the ack, RabbitMQ redelivers the message and the
  procedure returns the stored booking result or `ALREADY_CANCELLED`.

Every crash is recorded by `gw_restart_log`, which monitors each consumer (a killed process cannot record its
own death). `GET /health` shows, per restaurant, `restarts`, `last_restart_at` and `crashed_pids`: the last 20
dead processes with their pid, exit reason (`killed` for a kill), start time, death time and how long they lived.
The history is in memory only, so it starts empty again when the worker container restarts.

Try it on the running container. The recovery takes milliseconds, so the counter is how you see it happened:

```bash
docker compose exec erlang-worker /app/bin/gatherseat_worker eval "exit(whereis(gw_consumer_1), kill)."
curl -s http://127.0.0.1:8090/health
```

## Health endpoint
`GET /health` on port 8090 (published on `127.0.0.1` only). HTTP 200 for `UP` and `DEGRADED`, 503 for `DOWN`.

| Field | Meaning |
|---|---|
| `status` | `UP` all consumers ready, `DEGRADED` some ready, `DOWN` none ready |
| `node`, `nodes` | this Erlang node and every node it is connected to |
| `otp_release`, `uptime_seconds` | VM information |
| `workers.expected / alive / ready` | consumers configured / running / connected and consuming |
| `workers.restarts_total` | crashes of all consumers since the worker started |
| `workers.details[]` | per restaurant: `queue`, `pid`, `alive`, `ready`, `amqp_connected`, `db_connected`, `consuming`, `processed`, `started_at`, `last_error`, `restarts`, `last_restart_at`, `crashed_pids[]` (`pid`, `reason`, `started_at`, `died_at`, `uptime_seconds`; newest first, at most 20) |

The web app's `/api/health` asks this endpoint and includes the result under `data.erlang`.

## Run
Everything runs through Docker Compose from the repository root (the passwords come from `.env`):

```bash
docker compose up -d --build erlang-worker      # build the image and start the worker
docker compose logs -f erlang-worker
docker compose stop erlang-worker
```

Tests (no RabbitMQ or MySQL needed; they cover command handling, restart on kill and the health endpoint):

```bash
docker build --target test src/erlang
```

or locally with Erlang/OTP 27 or newer and rebar3: `cd src/erlang && rebar3 eunit`.

### Test a crash after a booking commits

Use a dedicated local database with the schema, procedures, and sample data loaded.
Start MySQL and RabbitMQ with `docker compose up -d mysql rabbitmq`. This
test starts its own Erlang worker, so run it on a stack without another
worker consuming the same queues.

Export `GATHERSEAT_DB_PASSWORD` and `GATHERSEAT_AMQP_PASSWORD` using the
values in your local `.env`. From the repository root on Windows PowerShell:

```powershell
$env:GATHERSEAT_RUN_CRASH_TEST = "1"
$env:GATHERSEAT_RESTAURANT_IDS = "2"
$env:GATHERSEAT_HEALTH_PORT = "0"
cd src/erlang
rebar3 eunit --module=gw_crash_recovery_tests
```

On Bash, run from the repository root:

```bash
cd src/erlang
GATHERSEAT_RUN_CRASH_TEST=1 GATHERSEAT_RESTAURANT_IDS=2 GATHERSEAT_HEALTH_PORT=0 \
  rebar3 eunit --module=gw_crash_recovery_tests
```

The test publishes one booking, pauses the consumer after MySQL commits,
and checks that the reply queue is still empty. It kills that consumer and
checks that RabbitMQ redelivers to a different PID. The replacement returns
the same reservation ID and MySQL still has one booking and one allocation.
A supervisor report with reason `killed` is expected. The test removes its
own fixture records.

## Developing

### Day-to-day loop
Run these from `src/erlang/` (tests) or the repository root (Docker). Local `rebar3` needs Erlang/OTP 27 or newer;
without it, use the Docker commands.

1. **Change the code.**
2. **Run the tests.** `rebar3 eunit` locally, or `docker build --target test src/erlang`. They need no RabbitMQ or MySQL.
3. **Run it for real.** `docker compose up -d --build erlang-worker`, then `curl http://127.0.0.1:8090/health` and
   `docker compose logs -f erlang-worker`. The health status must be `UP` with every worker `ready`.
4. **Test recovery.** Crash a consumer on purpose (command in [Restart behaviour](#restart-behaviour)) and check that
   `/health` shows `restarts` going up and the worker coming back `ready`.
5. **Test the whole path** through the web app (see the root README): a cancel must still return `CANCELLED`.
6. **Update the docs** that your change touches (this README, and `documentation/context/OUT_OF_SCOPE.md` for any shortcut).

### Adding a module or component
1. **Folder and name.** Create `src/<component>/` and name its modules `gw_*`. One folder per component.
2. **Keep logic testable.** Put decisions in plain functions that receive the database call or other side effect as an
   argument, like `gw_cancel:handle/2` does. Process code (`gen_server`) should only wire things together.
3. **If it is a supervised process,** give the module a `child_spec/0` and add it to `gatherseat_worker:init/1`. That
   main file is the only place where components are started; a component never starts another one.
   - Order matters: the top supervisor is `rest_for_one`, so a crash restarts everything listed **after** the crashed child.
   - Add its registered name to `registered` in `src/gatherseat_worker.app.src`.
4. **Configuration.** Read settings from environment variables in `gw_config`. Add them to the `erlang-worker` service in
   `compose.yaml` and to the [Configuration](#configuration-environment-variables-default) list below. Never hard-code passwords.
5. **Database.** Go through `gw_db` and stored procedures. Do not put SQL in other modules.
6. **Health.** If operators need to see its state, add it to `gw_health` (and the table in [Health endpoint](#health-endpoint)).
7. **Tests.** Add eunit tests in `test/`. For a supervised process add a restart test like `restart_on_kill` in
   `test/gatherseat_worker_tests.erl`; the tests there point RabbitMQ and MySQL at a closed port on purpose.
8. **Folder table.** Add the new folder and modules to the structure listing at the top of this file.

### Adding a new command (for example `book`)
`gw_dispatch` decodes each message and routes it by `operation` (`cancel` and `book` today; anything else gets
`UNSUPPORTED`). A new command needs:
1. a handler module in its own folder, written like `gw_cancel` and `gw_booking` (pure: it receives the decoded command and
   the database call as a function, and returns `{reply, Map}` or `{retry, Reason}`);
2. a database function in `gw_db` that calls the matching stored procedure;
3. a clause in `gw_dispatch:route/3` for the new `operation`, and the database function added to the `Handlers` map that
   `gw_consumer` passes in;
4. eunit tests for the handler and for the new route.

Keep the delivery rules: reply first, acknowledge after, and on a database error send no reply and no ack so the
message is retried. The stored procedure must be idempotent, because a message can be delivered more than once.

### Adding a dependency
Add it to `rebar.config`, then run `rebar3 upgrade <name>` (or `rebar3 get-deps`) so `rebar.lock` is updated, and commit
`rebar.lock`. Check that it compiles on OTP 29 (`docker build --target test src/erlang`); `amqp_client` 4.0 did not.

### Rules
- Do not commit `_build/` (it is git-ignored).
- Passwords come from `.env` through `compose.yaml`; never write them in code or in the README.
- After changing the RabbitMQ topology or the command format, change the worker, `messaging/contract.json` and
  `messaging/setup_rabbitmq.py` together, and tell the web app owner.

## Configuration (environment variables, default)
- `GATHERSEAT_RESTAURANT_IDS` `1,2` (`compose.yaml` sets `1,2,3,4,5,6` for the demo catalogue)
- `GATHERSEAT_EXCHANGE` `gatherseat.commands.v1`, `GATHERSEAT_QUEUE_PREFIX` `gatherseat.restaurant.`
- `GATHERSEAT_AMQP_HOST` / `_PORT` / `_USER` / `_VHOST`: `127.0.0.1` / `5672` / `gatherseat` / `/`
- `GATHERSEAT_DB_HOST` / `_PORT` / `_USER` / `_NAME`: `127.0.0.1` / `3307` / `gatherseat` / `gatherseat`
- `GATHERSEAT_HEALTH_PORT` `8090`
- `GATHERSEAT_AMQP_PASSWORD`, `GATHERSEAT_DB_PASSWORD` (required)

`compose.yaml` sets the host names for the Docker network (`mysql`, `rabbitmq`, port 3306).

Note: `amqp_client` older than 4.3 does not compile on OTP 29 (`street-address` macro), hence the pin.

## Group lifecycle

See [GROUP_INTEGRATION.md](GROUP_INTEGRATION.md) for the group state machine,
Java-compatible commands, SQL adapter handoff, tests and remaining integration dependency.

## Group event publisher

`gw_outbox` publishes committed group changes with mandatory routing and broker
confirms. Apply migration 005 on existing databases. The health report includes
`outbox.ready`, its published count and last error. See
[GROUP_EVENTS.md](../../documentation/GROUP_EVENTS.md) for setup, live tests and
the Java/WebSocket integration contract.
