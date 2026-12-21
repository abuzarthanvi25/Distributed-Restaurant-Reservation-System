# Waiting-list worker integration

The worker uses Haroon's merged migration 006 and retains migration 008's optional
`table_id` for normal and group bookings. It handles `waitlist_join`,
`waitlist_leave` and `waitlist_respond` exactly as defined in `messaging/contract.json`.
Commands carry the authenticated actor, restaurant and unique request ID. The
worker validates fields and queue ownership; SQL checks authorization, commits
allocation changes and records replayable results. A failed DB call is retried.

## Promotion and recovery

Promotion happens inside SQL when a reservation, group hold or waiting-list offer
releases a table. Earliest compatible entries win; the 10-minute offer is held
atomically. Expiry is terminal for that entry, not an automatic rejoin.
`gw_waitlist_recovery` scans overdue offers on startup and every five seconds after
its previous scan finishes (up to 100 offers per restaurant). It invokes
`waitlist_expire(offer_id, restaurant_id)` using MySQL's clock. Both workers may
scan; SQL rechecks the offer status and deadline under locks and promotes at most
once. No timer or in-memory allocation can survive incorrectly across a restart.

The outbox publishes the actual event type from the stored JSON, checked against
the routing key. Existing group events continue to use their existing topic and
payload. Waiting-list notification rows remain in MySQL: do not activate the
proposed waitlist outbox event until Java subscribes. An unroutable mandatory
publish would otherwise keep subsequent events pending.

## Testing

On an isolated sample-data stack with migrations 005–008 installed:

```sh
cd src/erlang
rebar3 eunit
```

Run the existing live crash and outbox tests as described in README.md, one at a
time without other workers. Run `python -m unittest tests.test_waitlist_bookings -v`
from the root on a separate SQL-only test stack; a live sweeper can race tests
which deliberately set deadlines in the past. Run the new AMQP waiting-list
integration test with a live worker (see its module docstring).

Unit mocks check validation, routing, retry, scan isolation and event types;
real SQL and RabbitMQ tests are necessary to verify the concurrency guarantees.
The Java waiting-list UI and its event binding are still separate integration work.
