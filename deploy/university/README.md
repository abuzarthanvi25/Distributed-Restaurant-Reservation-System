# University deployment and Mohamed's integration handoff

These are proposed roles for the five assigned Ubuntu containers. The team must
confirm the placement before installation. No remote installation has been performed.

| Host | Proposed service |
| --- | --- |
| 10.2.1.28 | Java web application on Tomcat 11, port 8080 |
| 10.2.1.29 | RabbitMQ, AMQP port 5672 |
| 10.2.1.30 | MySQL 8.4, port 3306 |
| 10.2.1.31 | Erlang worker A, health port 8090 |
| 10.2.1.32 | Erlang worker B, health port 8090 |

Java, Erlang and Maven are preinstalled according to the teacher. Tomcat, MySQL,
RabbitMQ and rebar3 still need availability checks and installation if absent.
These hosts are containers, so confirm systemd is PID 1 before using the unit below.
Docker is not a prerequisite for this native deployment.

## Access and prerequisites

Connect to the university OpenVPN using the teacher's actual configuration.
SSH to each assigned address. Verify host fingerprints through the university's
provided channel on the first connection. Use the supplied access credentials
interactively. They are intentionally absent from scripts and environment files.

Run `python3 deploy/university/check_readiness.py` from a machine on the VPN.
The script only reads connectivity and worker readiness. A TCP success does not
verify SQL authorization, web sessions or business correctness.

Before building, run `erl -noshell -eval 'io:format("~s~n", [erlang:system_info(otp_release)]), halt().'`.
The supplied OTP 28 supports the built-in json module used by this project.
Build for the target Linux architecture and OTP environment, using rebar3.

## Data and broker preparation — Haroon

For an empty database apply, in order, `db/gatherseat_schema.sql`,
`db/booking_commands.sql`, `db/sample_data.sql`, then
`db/migrations/005_group_outbox.sql`. The current schema and procedures already
contain group booking support. The Docker file mounts this same fresh setup.
Existing databases require migration review rather than replaying seed scripts.
Apply trigger migration 005 as a privileged migration user with writers stopped.
Choose demo slots in the future. Verify the resulting IDs before setting the
worker restaurant list. Never reset shared demo data while workers are processing.

Configure MySQL to accept the web and worker hosts and provision application
credentials. Configure RabbitMQ for the same hosts. The worker declares the
command exchange, queues and single-active-consumer setting. Java must bind its
events subscription as described in `documentation/GROUP_EVENTS.md`.

## Erlang service — Mohamed

On a build host with rebar3, from `src/erlang`:

```sh
rebar3 eunit
rebar3 as prod release
```

Copy the complete `_build/prod/rel/gatherseat_worker/` directory to
`/opt/gatherseat/worker/` on both worker hosts. Create the `gatherseat` service
account and give it ownership of that release directory (the runtime creates
logs and release files). Copy `worker.env.example` to
`/etc/gatherseat/worker.env`, substitute real application passwords, and make the
file root-owned with mode 0600. The supplied systemd service reads that file.

On hosts with systemd, install `gatherseat-worker.service` in
`/etc/systemd/system/`, then:

```sh
systemctl daemon-reload
systemctl enable --now gatherseat-worker
systemctl status gatherseat-worker
journalctl -u gatherseat-worker -n 100 --no-pager
```

If systemd is unavailable, the administrator must provide a process supervisor.
For an interactive diagnostic run, load the trusted environment file and run the
release's `foreground` command. Keep that session open during the diagnostic.

Both workers subscribe to all configured restaurant queues. RabbitMQ chooses the
active consumer per queue. This ensures standby coverage; it does not guarantee
that the active queues split evenly between workers. Both outbox publishers can
run safely because row claims use `FOR UPDATE SKIP LOCKED`.
Both group sweepers can attempt recovery; MySQL atomically decides each outcome.
Erlang distribution is not needed. Worker-crash recovery assumes MySQL and
RabbitMQ remain available.

## Java consumer — Abuzar

Set `GATHERSEAT_DB_URL=jdbc:mysql://10.2.1.30:3306/gatherseat`, the matching DB
user/password, `GATHERSEAT_AMQP_HOST=10.2.1.29` and matching AMQP credentials.
The web application currently accepts one Erlang health URL. Set it to worker A
and use the readiness script to inspect worker B independently. Aggregated web
health/failover is not implemented by this deployment file.

Consume `gatherseat.events.v1` using binding `restaurant.*.group_changed`.
Use HTTP-session identity for WebSocket recipients. Route to event user_ids,
strip that internal recipient array from browser payloads, refetch group/list/bell
views on events and reconnect, and retain polling. Finish this before claiming
end-to-end browser push.

## Final acceptance evidence

Use an isolated test database for integration suites. Follow opt-in commands in
`src/erlang/README.md` and `documentation/GROUP_EVENTS.md`. Record the exact git
revision, OTP/MySQL/RabbitMQ versions, test output and host addresses.

1. Run existing booking and group SQL tests and Erlang unit tests.
2. Run live outbox integration tests against the same target service versions.
3. Book and cancel through the browser and verify ownership in another session.
4. Accept a group invitation from a second browser and observe private push.
5. Expire a hold, including an overdue hold restored after worker restart.
6. Run contention tests and verify one table/slot allocation.
7. Pause after SQL commit, kill the consumer, and verify redelivery returns the
   saved request result and does not create another reservation.
8. Stop one entire Erlang service. Issue commands while the other stays up and
   verify replies, allocation consistency and outbox progress.
9. Restore the stopped service and verify both health endpoints.

A publisher may repeat an event after crashing between broker confirmation and
marking the SQL row sent. Consumers must deduplicate by event_id or handle
invalidation/refetch idempotently. Claim at-least-once delivery.

## Waiting-list dependency to agree before implementation

Main at revision 9d1a401 has no waiting-list tables, SQL procedures, Erlang
handlers or web endpoints. Group holds are implemented separately. Waiting-list
promotion and offer expiry cannot be validated until these interfaces exist.

Use the following proposed contract as the team decision, then implement all
three layers together:

- Fixed party size and one dining slot per entry; queue order by created_at and
  entry ID. Earliest compatible entry whose members are still eligible wins.
- An offer reserves a table in table_allocation in the same SQL transaction as
  its persisted deadline and event. Ordinary/group booking must see that hold.
- Acceptance verifies recipient, status and MySQL deadline and creates the
  reservation atomically. Duplicate request IDs return the original result.
- Expiry releases an offer atomically and offers capacity to the next eligible
  entry. Proposed rule: expire the entry too, so it cannot block later entries.
- Haroon supplies atomic join, leave, accept and reconcile procedures with
  request result storage and outbox events. Reconcile expires overdue offers
  and promotes eligible entries under database locks, safely with two workers.
- Mohamed wires validated AMQP commands and supervised periodic reconcile calls
  with retry after database outages. Persisted SQL state allows restart recovery.
- Abuzar supplies join/leave/accept screens and private event handling.

This policy and API are proposals, not an implemented waiting-list feature.
