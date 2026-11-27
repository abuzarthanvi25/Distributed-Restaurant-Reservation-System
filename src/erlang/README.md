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
│   ├── cancel/   gw_cancel           pure handling of the `cancel` command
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
- Replies: `CANCELLED`, `ALREADY_CANCELLED` (the procedure is idempotent), `REJECTED` (business error,
  bad or missing fields, malformed JSON) and `UNSUPPORTED` (any operation other than `cancel`).
- Any other database error: no reply, no ack, the message goes back to the queue after 1.5 s and is retried. The
  web app meanwhile sees a timeout, which it reports as an unknown outcome.
- The worker declares its own durable topic exchange, queues and bindings when it connects.

## Restart behaviour
- A consumer that crashes is restarted by `gw_consumer_sup`, resubscribes to its queue, and the other
  consumers are untouched (up to 10 restarts in 10 seconds, then the supervisor escalates).
- A consumer whose RabbitMQ channel or MySQL connection dies stays alive and reconnects after 2 s.
- If a consumer dies after the database commit but before the ack, RabbitMQ redelivers the message and the
  procedure answers `ALREADY_CANCELLED`, so the effect is never repeated.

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

## Configuration (environment variables, default)
- `GATHERSEAT_RESTAURANT_IDS` `1,2`
- `GATHERSEAT_EXCHANGE` `gatherseat.commands.v1`, `GATHERSEAT_QUEUE_PREFIX` `gatherseat.restaurant.`
- `GATHERSEAT_AMQP_HOST` / `_PORT` / `_USER` / `_VHOST`: `127.0.0.1` / `5672` / `gatherseat` / `/`
- `GATHERSEAT_DB_HOST` / `_PORT` / `_USER` / `_NAME`: `127.0.0.1` / `3307` / `gatherseat` / `gatherseat`
- `GATHERSEAT_HEALTH_PORT` `8090`
- `GATHERSEAT_AMQP_PASSWORD`, `GATHERSEAT_DB_PASSWORD` (required)

`compose.yaml` sets the host names for the Docker network (`mysql`, `rabbitmq`, port 3306).

Note: `amqp_client` older than 4.3 does not compile on OTP 29 (`street-address` macro), hence the pin.
