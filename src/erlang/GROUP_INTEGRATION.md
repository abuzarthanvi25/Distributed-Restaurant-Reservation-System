# Erlang group lifecycle

## Current delivery and dependency

This branch adds the Erlang group state machine, supervision, command routing,
MySQL adapter and recovery scanner on top of main commit 3431228. Java's existing
`group_create`, `group_respond`, `group_confirm` and `group_cancel` names are used.
All implementation changes are under `src/erlang`.

The repository currently has no `group_booking`/`group_member` tables or group
stored procedures. The interface below is a proposed handoff for Haroon to
implement and approve. A working group UI and live SQL integration remain blocked
until that migration is supplied. The Erlang test double validates lifecycle
behavior, supervision and replay handling. It cannot validate real database
constraints, transaction isolation, RabbitMQ group delivery or outbox delivery.
Ordinary book/cancel commands retain their existing handlers.

## Proposed rules

Membership is fixed at creation. The organizer is an accepted member and counts
as one guest. Each invitee is a registered customer. The whole party occupies one
held table. The final acceptance confirms the group automatically. An invited
member's decline during the hold cancels the group and releases its allocation.
A pending group expires when the database clock reaches its stored deadline.
`group_confirm` remains supported for Java's organizer action and must be safe
when automatic confirmation has already occurred. These rules need team agreement.

## Modules and communication

* `gw_groups` validates group commands and locates their supervised process.
* `gw_group` is a `gen_statem` per restaurant/group, with restoring, pending and
  closed states. The pending state has one deadline timer. Replies are sent through
  the existing consumer after the database operation returns.
* `gw_group_sup` restarts a killed state machine. Each restart reloads SQL state.
* `gw_group_recovery` scans every configured restaurant every five seconds,
  including already overdue pending groups, and reconstructs their state machines.
* `gw_db` opens a short-lived connection for each group database operation. The
  connection is always closed, including on failure. This avoids sharing a MySQL
  connection between competing group processes.

The consumer continues using manual acknowledgement after handling and replying.
An infrastructure error returns `retry`, which keeps the existing broker requeue
behavior. The caller must reuse the request ID after a timeout.

## Commands matching the Java layer

Create:

```json
{"request_id":"gcreate-1-example-token","operation":"group_create",
 "actor_id":1,"restaurant_id":1,"slot_id":28,
 "invitees":["customer2@gatherseat.test"]}
```

Respond:

```json
{"request_id":"grespond-7-2-example-token","operation":"group_respond",
 "actor_id":2,"restaurant_id":1,"group_id":7,"response":"accept"}
```

`response` is `accept` or `decline`. Confirm and cancel carry the same envelope
with operation `group_confirm` or `group_cancel` and omit `response`. Java obtains
the actor ID from the authenticated session. Erlang validates the command shape,
and SQL must check membership, organizer rights and restaurant ownership again.
The worker preserves the request ID in every reply.

Reply examples:

```json
{"request_id":"gcreate-1-example-token","code":"GROUP_CREATED","group_id":7,"guests":2}
```

```json
{"request_id":"grespond-7-2-example-token","code":"GROUP_CONFIRMED",
 "group_id":7,"reservation_id":12,"guests":2}
```

Other Java-supported success codes are `RESPONDED` and `GROUP_CANCELLED`.
Business refusals include `NO_TABLE`, `UNKNOWN_INVITEE`, `MEMBER_SLOT_CONFLICT`,
`SLOT_UNAVAILABLE`, `GROUP_EXPIRED`, `GROUP_CLOSED`, `NOT_INVITED`,
`NOT_ORGANIZER`, `CONFLICT` and `REJECTED`.

## Database handoff

The adapter calls these exact procedure signatures. Request IDs are strings,
IDs are integers and invitees is a JSON array encoded as text.

| Procedure | Parameters in order |
|---|---|
| `group_create` | request_id, actor_id, restaurant_id, slot_id, invitees_json |
| `group_respond` | request_id, actor_id, restaurant_id, group_id, response |
| `group_confirm` | request_id, actor_id, restaurant_id, group_id |
| `group_cancel` | request_id, actor_id, restaurant_id, group_id |
| `group_expire` | group_id, restaurant_id |

Each returns exactly one row containing a JSON document with a string `code`.
Creation includes `group_id`. Confirmed results include `reservation_id`.
The database chooses the hold duration and persists `deadline_at` on creation.
It must return a stored result when the same request ID and payload are retried,
and reject reuse with a different payload. This includes refusals, so their
results remain stable across retries.

Recovery uses these queries in `gw_db`:

```sql
SELECT id FROM group_booking
WHERE restaurant_id = ? AND status = 'PENDING';

SELECT status,
       GREATEST(0, TIMESTAMPDIFF(MICROSECOND, NOW(6), deadline_at) DIV 1000)
FROM group_booking WHERE id = ? AND restaurant_id = ?;
```

Status values are `PENDING`, `CONFIRMED`, `CANCELLED` and `EXPIRED`, matching
Java's `GroupDao`. Supply the other group/member columns queried by that DAO.

Database responsibilities for safety:

* Lock the group before modifying its membership responses or final status.
* Only confirm a pending group whose deadline is strictly after the SQL clock
  and whose fixed members have all accepted. Only expire when deadline <= NOW.
* Check the persisted deadline on every mutating command, even when the Erlang
  timer has not run. A confirmation racing with expiry has one final outcome.
* Reserve table/slot capacity during the hold using the same constraints as
  ordinary bookings. Extend `book_table` so a held group allocation cannot be
  taken by an ordinary booking, and enforce member/slot conflicts across both.
* Commit group state, allocations, request results and eventual outbox records
  atomically. Confirmation converts the existing hold without losing its table.
* Cancellation/expiry release every held table and member allocation atomically.
* Expiry is an idempotent conditional transition. An early timer or a duplicate
  scanner cannot expire a confirmed group. It returns the current outcome.
* Validate request actor, operation, group and restaurant inside the transaction.
* Publish notifications through the shared transactional outbox when available.
  This branch does not add a competing publisher or send pre-commit events.

## Recovery and failure behavior

A timer never decides expiry alone. It asks SQL to apply the conditional expiry,
then reloads the snapshot and remaining milliseconds from the database clock.
An early timer is re-armed. Database outages defer expiry and return retry for
commands. Reconnection never invents a confirmation.

A killed group process is restarted by its supervisor and restores the deadline.
Restarting the entire worker reconstructs pending processes through the scanner.
Closed processes retire after a minute. Requests after retirement still reach SQL
for replay and authorization. Multiple worker instances may scan the same group.
SQL conditional updates and uniqueness constraints must therefore be sufficient
to prevent duplicate effects. Erlang's local mailbox provides local serialization.

## Tests and demonstration

From `src/erlang`:

```bash
rebar3 eunit
rebar3 eunit --module=gw_group_tests
```

The group test suite uses `gw_group_test_store`, an isolated transaction adapter
whose state survives a group process crash. It covers acceptance, decline,
expiry, 100 concurrent responses, repeat requests, changed payload reuse,
unauthorized responses, supervisor restart, deadline restoration and DB failure.

Once Haroon supplies the migration, run the shared Docker stack and demonstrate:

1. Create a hold through Java and verify an ordinary booking cannot claim it.
2. Accept as all fixed members and verify one confirmed reservation.
3. Decline or let the deadline pass and verify capacity is released.
4. Race the final acceptance with expiry and inspect one terminal SQL status.
5. Kill the group process and verify its persisted deadline is restored.
6. Repeat a request after commit and verify the same reservation ID and one row.
7. Restart the entire Erlang worker while a hold is overdue and verify recovery.

Live group validation must be recorded after the SQL migration is available.

## Oral presentation

The group process remembers which lifecycle phase it is in. Its mailbox
serializes local actions, while MySQL keeps durable state and decides competing
transitions across instances. Timers wake a process up to check the stored
deadline. A restart reloads that deadline, so restarting never grants extra time.
RabbitMQ can repeat a request. Persisted request results make that repetition safe.
