# Group event publishing and Java handoff

## Delivered flow

A group/member change writes an `event_outbox` row inside the procedure's InnoDB
transaction. The Erlang `gw_outbox` process claims one pending row with
`FOR UPDATE SKIP LOCKED`, publishes it to `gatherseat.events.v1` with mandatory
routing and publisher confirms, then marks it sent and commits. Rollback or
publisher failure leaves the row pending. Expiry through `group_expire` follows
exactly the same path.

Migration 005 installs transaction-scoped triggers, so the existing group
procedures need no duplicated event-writing code. Creation is captured after the
last fixed member is inserted. Changes to responses, group status or linked
reservation are captured only when those values actually change. Stored-result
replays do not create more events. Cancellation of a confirmed group through
ordinary `cancel_booking` is captured too.

A final acceptance or decline can create both a response event and a status event
in one transaction. Both are invalidations. Receivers refetch the current state,
so an older PENDING payload cannot revert a confirmed screen.

## Event contract for Abuzar

Exchange `gatherseat.events.v1` is durable and uses topic routing. Each Tomcat
instance should use its own queue bound to `restaurant.*.group_changed`. A shared
queue across instances would send an event to only one instance's local sessions.

Routing key `restaurant.2.group_changed` carries:

```json
{
  "version": 1,
  "event_id": "9e5e415a-c12d-11f1-8c94-0242ac120002",
  "type": "group_changed",
  "user_ids": [1, 2, 4],
  "group_id": 7,
  "restaurant_id": 2,
  "slot_id": 28,
  "status": "CONFIRMED",
  "reservation_id": 12
}
```

`reservation_id` is null until confirmation. `event_id` is stable on redelivery
and also supplied as the AMQP message_id. No emails or notification text are
included. `user_ids` lists all fixed members, including the organizer and a member
who just declined. It is internal routing metadata.

Abuzar's remaining integration:

1. Consume the exchange through one queue per Tomcat instance.
2. Associate WebSocket sessions with the authenticated HTTP session user ID at
   handshake. Never accept a browser-provided user ID as authentication.
3. Deliver only to sessions whose user ID occurs in `user_ids`. Remove the
   recipient list before sending to browsers. Avoid the current flat broadcast.
4. Connect `GSEvents` on group/detail/list pages. On `group_changed`, refetch the
   authorized group and group list and refresh `/api/notifications` for the bell.
   `ui.js` currently handles notification text/echo events. This contract sends
   an invalidation, so add a bell refetch handler rather than displaying its type.
5. Keep existing polling at 5/10/15 seconds. Refetch on WebSocket reconnection.
   Polling recovers events missed during a disconnected/exclusive queue lifetime.
6. Deduplicate `event_id` before any side effect. Repeated refetches are safe and
   can be debounced. Do not treat delivery order as authoritative state order.

`messaging/contract.json` contains the machine-readable example and semantics.
This branch supplies the database-to-broker portion. It does not modify Java or
client polling and does not claim the browser WebSocket delivery is implemented.

## Apply to an existing development stack

Fresh Docker volumes run migration 005 after schema, procedures and sample data.
For an existing volume, stop reservation writers while installing the triggers.
From Bash at the repository root:

```bash
docker compose stop erlang-worker gatherseat-web
docker compose exec -T mysql sh -c 'mysql -u root -p"$MYSQL_ROOT_PASSWORD" gatherseat' \
  < db/migrations/005_group_outbox.sql
docker compose up -d --build erlang-worker gatherseat-web
```

Use MySQL root, as with migration 004. Trigger installation needs elevated
privileges with binary logging enabled. The migration preserves reservations and
outbox rows and can be reapplied while writers are stopped. Migration 004 or its
equivalent fresh schema/procedures must already be present.

The publisher declares the events exchange itself. Until a Java instance or test
queue binds to the event routing key, mandatory publishes return unroutable and
remain pending. This is visible in logs and in `GET /health` under `outbox`.
The outbox publishes only restaurants in `GATHERSEAT_RESTAURANT_IDS`.
`GATHERSEAT_EVENT_EXCHANGE` optionally overrides the default events exchange.

Inspect backlog with:

```sql
SELECT COUNT(*) AS pending FROM event_outbox WHERE published_at IS NULL;
```

## Delivery guarantees and limits

Multiple publishers may serve the same restaurant safely. A transaction locks
its claimed outbox row, and another publisher skips it. The SQL transaction spans
one publish/confirmation with a five-second confirm timeout. There is no shared
in-memory ownership or lease to become stale.

A crash after broker confirmation but before SQL commit can publish twice. Both
copies have the same event ID. This is at-least-once publication, and consumers
must tolerate duplicates. A broker confirmation alone does not prove a browser
received or rendered an event. Unroutable messages, nacks and timeouts are retried.
A lost SQL commit reply may also cause replay. Published rows are retained for
inspection, so later operational cleanup should retain enough history for the
team's demonstration and debugging needs.

Business commands continue to succeed while the event publisher is unavailable.
The outbox records survive and are retried when connectivity returns. SQL remains
authoritative. The root health report exposes outbox readiness separately from
reservation consumer readiness.

## Verification

Existing Erlang tests:

```bash
cd src/erlang
rebar3 eunit
rebar3 as prod release
```

Live SQL tests on an isolated sample-data database, with migration 005 applied
and no publisher running:

```bash
python -m unittest tests.test_group_bookings tests.test_group_events -v
```

The SQL tests inspect pending events, so the publisher should be stopped during
that stage. Set the normal database configuration variables used by the existing
tests. The optional broker test in `test_group_bookings` remains skipped unless
you explicitly enable its existing flag.

Live Erlang publication checks require RabbitMQ, sample data, migration 005 and
no other Erlang worker. Set both database and AMQP passwords and host/port values,
then run from `src/erlang`:

```bash
GATHERSEAT_RUN_OUTBOX_TEST=1 GATHERSEAT_RESTAURANT_IDS=1,2 GATHERSEAT_HEALTH_PORT=0 \
  rebar3 eunit --module=gw_outbox_integration_tests
```

This test creates and removes its own group/slot fixtures and a unique broker
queue. Use a disposable test stack with no unrelated pending outbox rows. It
starts the worker application, checks unroutable retry, confirms delivery, kills
the publisher after confirmation and verifies identical replay, runs two
publishers concurrently, checks persisted expiry recovery and delivery after a
broker connection outage, then kills a reservation consumer after the group
acceptance commits and verifies the stored reply and single allocation. It also
checks group creation/cancellation through RabbitMQ and expiry after restarting
the entire worker application.

Recorded validation for this branch used Erlang/OTP 27, MySQL 8.4.13 and RabbitMQ
4.1.6. All 43 existing Erlang tests passed. Fourteen live SQL tests passed (the
older optional Python broker test was skipped). The opt-in Erlang integration
scenario passed all broker/recovery stages above. Production release assembly
passed. Docker images and browser WebSocket delivery were not exercised here.

## Java and browser side (delivered)

- `GroupEventConsumer` (started from `AppLifecycle`) declares the exchange, creates an exclusive auto-delete queue
  bound to `restaurant.*.group_changed` and reconnects with a 5 s retry. Automatic connection recovery is off on
  purpose: an exclusive queue dies with its connection, so everything is declared again on reconnect.
- `GroupEventRouter` drops repeated `event_id` values (bounded memory), removes `user_ids` and gives the browser only
  `{"type":"group_changed","groupId":7,"status":"CONFIRMED"}`.
- `HttpSessionConfigurator` and `EventEndpoint` keep a user id to sessions map from the authenticated HTTP session.
  Anonymous connections are closed. A connection whose HTTP session ended is closed instead of receiving events.
- `gs-events.js` connects on every signed-in page and dispatches `reconnected`. The group page, My groups and the
  bell refetch on `group_changed` and after a reconnect. Polling stays as a fallback.
