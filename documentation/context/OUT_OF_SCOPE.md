# Out of scope and open risks (web authentication task)

Things we noticed while building authentication, customer/manager roles, My bookings and cancel, and chose **not** to do, plus integration risks found along the way. Written for review at the end of the task. Each entry says why it was skipped and what it would take.

**How to read it.** *Risk* is the impact if the item stays undone. *Effort* is a rough estimate. Sections by topic: [Security](#security), [Roles and access](#roles-and-access), [Data and schema](#data-and-schema), [Architecture and integration](#architecture-and-integration), [Quality](#quality), [My bookings](#my-bookings-m4), [Cancel](#cancel-m5), [Erlang worker in Docker and health](#erlang-worker-in-docker-and-the-health-api-m7), [Integration risks with Mohamed's branch](#integration-risks-with-the-persistence-messaging-branch-m6).

**Most important before this is used for real:** S2 (HTTPS and Secure cookie), S3 (anyone can register as Manager), S6 (shared dev password in the seed), E1 (public health details) and the integration risks I1 to I4.

## Security

| # | Item | Why skipped | Risk | Effort |
|---|---|---|---|---|
| S1 | **Login rate limiting / lockout.** Wrong passwords can be tried without limit. | Needs a counter store and a lockout policy decision. | Medium (brute force) | Small |
| S2 | **Secure cookie and HTTPS.** The session cookie is not marked `Secure`. | Local development runs on plain HTTP. `web.xml` has a comment where to add it. | High in production, none locally | Small plus TLS setup |
| S3 | **Anyone can register as a Manager** (the role picker you chose). | Chosen for the course demo. | High if ever deployed | Small: seed managers only, or add an invite code |
| S4 | **Per-user WebSocket identity.** The `/ws/events` handshake now needs a signed-in user (anonymous gets a redirect). But the endpoint does not know which user or role a connection belongs to, and `broadcast` sends to everyone. | Belongs to the notification feature. | Medium once real events are sent | Medium: `ServerEndpointConfig.Configurator` reading the `HttpSession` |
| S5 | **Password reset, email verification, change password.** | Not part of a basic auth flow. | Low for a demo | Medium to large (needs email) |
| S6 | **Shared development password.** All 3 seed users share one known password (`GatherSeat#2026`). | Needed so the team can log in. | High if the seed is used outside development | Small: remove the hashes from the seed and register real accounts |
| S7 | **Post-login "return to the page you wanted".** Login always goes to the role's home page. | A `next` parameter needs open-redirect protection. | None | Small |
| S8 | **Stronger password rules** (breached-password check, complexity). Only the length is checked. | Keeps the UI simple. | Low | Small |
| S9 | **Audit log of logins and role-denied requests.** Only console messages. | Not requested. | Low | Small to medium |

## Roles and access

| # | Item | Why skipped | Risk | Effort |
|---|---|---|---|---|
| R1 | **Manager features** (restaurants, tables, dining slots, reservations). Managers only see a placeholder dashboard. | Separate feature, as agreed. | None | Large |
| R2 | **Restaurant ownership.** The schema has no link between a manager and a restaurant, so any manager could manage any restaurant later. | Needs a schema change that was not requested. | Medium once manager features exist | Small to medium |
| R3 | **Managers cannot use `/api/restaurants`** (it is customer-only under the current policy). | Managers need no restaurant list yet. | None | Small |
| R4 | **Changing a user's role** after registration. | No admin role exists. | None | Medium |

## Data and schema

| # | Item | Why skipped | Risk | Effort |
|---|---|---|---|---|
| D1 | **`Restaurant` model does not match the DB.** The Java model has description, address and cuisine. The table only has name and city. `/api/restaurants` still returns hard-coded data. | Restaurants are not part of this task. | None for auth | Small |
| D2 | **Migration tooling.** Migrations are plain SQL files run by hand. A second run of migration 001 fails. | Fine for a course project. | Low | Medium (Flyway or Liquibase) |
| D3 | **Waiting lists and the outbox table.** Not in the schema yet. (Group bookings are: see "Group bookings (G)".) | Other team members' scope. | None | Large |

## Architecture and integration

| # | Item | Why skipped | Risk | Effort |
|---|---|---|---|---|
| A1 | **Cancel is the only command the worker handles.** `src/erlang/` replaced the earlier demo worker, but booking, group holds, waiting lists and the outbox are still missing. The cancel reply format is not yet agreed with the Erlang owner. We assumed `{request_id, code, reservation_id, message}` with codes CANCELLED, ALREADY_CANCELLED, REJECTED and UNSUPPORTED (the contract only shows the booking reply). `cancel_booking` has no request-id de-duplication, but it is idempotent (a repeat returns ALREADY_CANCELLED). | Other features are the Erlang owner's scope. | Medium (integration surprises) | Depends on the features |
| A2 | **Booking creation from the web UI.** Only viewing and cancelling are in this task. | Not requested. | None | Medium |
| A3 | **Deployment.** Only the Erlang worker runs in Docker (`erlang-worker` in `compose.yaml`). The web app still runs on a local Tomcat and has no Dockerfile, and the IntelliJ run configuration assumes context path `/`. Tomcat needs `GATHERSEAT_DB_PASSWORD` set by hand. | Infrastructure belongs to the persistence/deployment owner. | Low | Medium |
| A4 | **`restaurants.js` hard-codes `ws://localhost:8080/ws/events`** and duplicates `gs-events.js`. | Does not affect auth. | Low | Small |
| A5 | **Reading data in Java vs. the architecture.** Java reads with SQL directly, as the infrastructure guide says. A read cache or read-replica was not considered. | Not needed at this scale. | None | n/a |

## Quality

| # | Item | Why skipped | Risk | Effort |
|---|---|---|---|---|
| Q1 | **Browser-based UI testing.** Checks so far use curl against a running Tomcat. | No browser automation set up. | Low | Medium |
| Q2 | **Accessibility audit** (screen reader, contrast). Basic practice only: labels, focus outline, `role="alert"`. | Minimal UI requested. | Low | Small |
| Q3 | **Internationalisation.** All text is English and hard-coded. | Not requested. | None | Medium |

## My bookings (M4)

| # | Item | Why skipped | Risk | Effort |
|---|---|---|---|---|
| B1 | **Pagination, sorting, filtering and search** of bookings. The list returns every booking. | A customer has few bookings at this scale. | Low | Small to medium |
| B2 | **Upcoming vs past grouping.** Past bookings are listed with the rest. | Keeps the page simple. | None | Small |
| B3 | **Live updates.** The list loads once. A booking changed elsewhere appears only after reload. | Needs the WebSocket events feature. | Low | Medium |
| B4 | **Time zones.** Slots are stored without a time zone and shown as stored. | The schema has no time zone. | Low for one city | Medium |
| B5 | **Booking detail view and table number.** Not shown, although the query could include them. | Minimal UI. | None | Small |
| B6 | **Automated browser test of the page.** The API and page delivery were tested with curl, and the JavaScript was syntax-checked. Rendering was not checked in a browser. | No browser tooling here. | Low | Medium |

## Cancel (M5)

| # | Item | Why skipped | Risk | Effort |
|---|---|---|---|---|
| C1 | **Cancellation rules.** Any confirmed booking can be cancelled, including past ones or ones starting soon. No cut-off time and no fee. | The procedure has no such rule and none was requested. | Low | Small |
| C2 | **Unroutable command path is untested.** The command is published as mandatory, so a missing queue should give 503 quickly. Only "broker unreachable" (503) and "no consumer" (unknown outcome) were tested. | Needs a booking at a restaurant without a queue, and the seed data has none. | Low | Small |
| C3 | **Waiting-list promotion after a cancel.** A freed table is not offered to anyone. | Waiting lists are a separate feature. | None | Large |
| C4 | **Notification of the cancellation** (email or WebSocket event). The page refreshes only for the user who cancelled. | Needs the events and outbox feature. | None | Medium |
| C5 | **Worker limits.** It calls the older `cancel_booking` procedure (see I2), and it logs a stack trace every 2 s while MySQL is unreachable (from the MySQL client library). | Booking and the rest are other features. | Low | Small |
| C6 | **Worker test coverage.** Restart behaviour (consumer killed, AMQP channel and MySQL connection killed, a burst of kills) and the full web path were tested live. The database-outage retry was only unit-tested, because the shared MySQL was not stopped. The restaurant 2 queue was checked with real cancels only briefly. | Stopping the shared database was not allowed. | Low | Small |

## Integration risks with the persistence-messaging branch (M6)

Found by reading `origin/mohamed/persistence-messaging` (not merged into this branch, not run by me). It documents a different contract and database layer than the infrastructure this task was built and tested against. These need a team decision before the web app or the cancel worker are joined to it.

| # | Item | What differs | Risk | Effort |
|---|---|---|---|---|
| I1 | **`app_user` shape.** The branch defines `app_user` with only an `id` column. Login needs `name`, `email`, `password_hash` and `role`. | Merging that schema as-is would break login and registration. | High | Small to medium: keep our columns, or store login data in its own table |
| I2 | **Database procedure.** The branch's worker calls `apply_reservation_command(...)`, which returns a JSON result. The cancel worker (`src/erlang/`) calls `cancel_booking(...)`. | Different procedure, different result codes (`RESERVATION_NOT_FOUND`, `NO_TABLE` and others). | High | Small: switch the cancel worker to the new procedure |
| I3 | **Exchange type and queue arguments.** The branch documents a durable *direct* exchange and a single-active-consumer queue. `messaging/setup_rabbitmq.py` and the current contract declare a *topic* exchange and plain queues. | RabbitMQ refuses to re-declare an existing exchange or queue with different settings (`PRECONDITION_FAILED`). | Medium | Small, but needs one agreed definition and a reset of the broker volume |
| I4 | **Request id rules.** The branch accepts 1 to 64 ASCII letters, digits, `_` and `-`, scoped per user. Our web app sends `cancel-<reservation id>-<client token>`. The browser's token is a 36-character UUID, so real ids are at most 62 characters, but the server accepts tokens up to 64. | An id over 64 characters would be rejected. | Low | Small: limit the token to 38 characters |
| I5 | **Command shape and reply codes.** The branch's command has a `"version": 1` field that our web app does not send. Its cancel reply code is `CANCELLED`, and not-found is `RESERVATION_NOT_FOUND`. Our web app already treats any unknown code as a rejection, so that part works. | Possible rejection of commands without `version`. | Low | Small |
| I6 | **Publisher confirms.** The branch recommends confirms plus retry on timeout. The web app publishes persistent, mandatory messages but does not wait for confirms. | A broker crash right after publish could lose a command, and the user would see "unknown". | Low | Small |
| I7 | **Event outbox and events.** The branch adds an outbox and `reservation.*` events. The web app does not consume them. | The page does not update live. | None | Medium (see B3, C4) |

## Group bookings (G)

| # | Item | Why skipped | Risk | Effort |
|---|---|---|---|---|
| G0 | **The group logic is stubbed.** `db/group_commands.sql`, `gw_group`, `gw_expiry` and the group wrappers in `gw_db` refuse every command (the stub procedures raise SQLSTATE 45000, the worker replies REJECTED, the page says "This group request could not be completed."). The Java layer and the UI work against the real schema. `book_table` and `cancel_booking` have no group logic, so notifications for group events are not written. `tests/test_group_booking.py` and the group tests of `tests/test_notifications.py` are skipped. The full implementation is in git history: `01d36ea` (SQL), `cdbf7b3` (Erlang) and `3048b08` (SQL with notifications). | Group logic is the Erlang and persistence owners' part of the project. | High: a user can open the group screens but cannot create or answer a group | Medium (restore the procedures, then the worker, then re-enable the skipped tests) |
| G1 | **No push for group events.** The group page polls every 4 seconds while the group is pending, and the notification bell polls every 15 seconds (see "Notifications (N)"). `EventEndpoint.broadcast` is not wired to RabbitMQ yet (see the outbox work). | Needs the outbox and event bridge, which belong to the persistence-messaging task. | Low (a delay of up to 15 seconds) | Medium |
| G2 | **Members cannot leave after confirmation.** Only the organizer can cancel, which cancels the whole group. | Not required by the project rules. | Low | Small to medium |
| G3 | **The table is not re-picked when people decline.** A group of 6 where 4 decline keeps the 6-seater. | Avoids a re-allocation race. The docs fix membership during the hold. | Low (a bigger table than needed) | Medium |
| G4 | **Invitees are found by exact email only.** There is no user search and no invitations to people who have no account. | A user search endpoint leaks who has an account. | None | Medium |
| G5 | **The hold length (15 minutes) is a constant in `create_group`.** The organizer cannot choose it. | Keeps expiry easy to demo and test. | None | Small |
| G6 | **Expiry is checked every 5 seconds** (`gw_expiry`). A hold stays in `table_allocation` up to about 5 seconds after its deadline. Confirm, respond and the group page already treat it as expired, and `book_table` already counts the organizer as free again, but its table stays unavailable until the sweep. | A sweep is simpler than a timer per group and survives restarts. | Low | Small: sweep more often, or release in `book_table` |
| G7 | **`member_slot_busy` is a stored function** and needs `READS SQL DATA`. If the MySQL server runs with binary logging and an account without SUPER creates it, MySQL may refuse unless `log_bin_trust_function_creators` is on. The Docker init scripts run as root, so this does not occur there. | One shared rule for four procedures. | Low | Small |
| G8 | **No Erlang test against a real database for group commands.** The handlers and the sweep are unit tested with fake database functions. The procedures are tested in `tests/test_group_booking.py`. The full path (web, RabbitMQ, worker, MySQL) was not run in the browser in this task. | Needs the whole Compose stack with the new migration. | Medium (integration surprises) | Small |

## Notifications (N)

| # | Item | Why skipped | Risk | Effort |
|---|---|---|---|---|
| N1 | **Polling, not push.** The bell asks the server every 15 seconds while the page is visible (and when the bell is opened or the tab becomes visible again). A notification can take up to that long to show. A toast appears for notifications about other people's actions (invitations, answers, group outcomes), not for booking confirmations and cancellations, because the page that caused those already says so. | The event bridge (`gatherseat.events.v1`, outbox) is not built. When it is, a `notification` WebSocket event already makes the bell refresh at once. | Low | Medium |
| N2 | **No email or other channels.** In-app only. | Not required by the project. | None | Medium |
| N3 | **Only the 20 newest notifications are shown, and nothing is ever deleted.** The table grows. | Keeps the feature small. | Low | Small: a purge job, or paging |
| N4 | **Marking read is written by the web app** (`NotificationDao.markRead`), while every booking and group change goes through the worker. It is personal display state and safe to repeat. | Sending it through RabbitMQ would add a failure mode to a click on the bell. | None | Small |
| N5 | **No foreign key on `notification.user_id`.** A foreign key made the group procedures deadlock (shared lock on the user row after the group row). Notifications of a deleted user would stay. Users are never deleted today. | Lock order is more important. | None | Small |
| N6 | **Managers have a bell but get no notifications.** Nothing is addressed to managers yet. | No manager features exist yet. | None | Small |
| N7 | **Texts are English and built in SQL**, with the restaurant name and the slot time in the database's time zone. | Keeps the rule "written in the same transaction" simple. | Low (time zone differences between database and browser are not corrected) | Medium |

## Erlang worker in Docker and the health API (M7)

| # | Item | Why skipped | Risk | Effort |
|---|---|---|---|---|
| E1 | **`/api/health` is public and detailed.** It shows node names, process ids (including the pids of crashed processes), queue names and connection state to anyone who can reach the web app. | The health check was asked for in full detail. | Medium outside a trusted network | Small: show details only to managers, or put the endpoint behind the proxy |
| E2 | **One worker container only.** The architecture shows two Erlang workers on two machines, each standby for the other's restaurants. Here one container serves all restaurants, so a lost container means no cancels until it restarts. Docker restarts it after a real crash (tested by halting the VM), but not after `docker kill` or `docker stop`, which count as manual stops (`restart: unless-stopped`). | Two-machine deployment is out of this task. | Medium | Medium to large |
| E3 | **Fixed Erlang cookie** (`config/vm.args`). The node's distribution port is not published, so it is not reachable from outside the container. | Not needed for a single node. | Low | Small: read the cookie from an environment variable |
| E4 | **The health HTTP server is hand-written** (plain `gen_tcp`, no extra library). It answers `GET /health` only, with no TLS and no authentication. | Avoids another dependency for one endpoint. | Low | Small: use a web library if more endpoints are added |
| E5 | **The worker declares the exchange and queues itself** (durable topic exchange, plain durable queues). If the team settles on different definitions (see I3), both the worker and `messaging/setup_rabbitmq.py` must change together. | Definitions are not agreed yet. | Medium | Small |
| E6 | **No automated test of the Docker setup** (compose up, health, cancel). It was checked by hand. | No CI in the project yet. | Low | Medium |
| E7 | **Crash history is in memory only.** The restart counter and the list of dead pids (last 20 per restaurant) are lost when the worker container or the Erlang VM restarts, and a crash of the history process itself clears them. They are not stored in MySQL or logged to a file. | A durable crash log was not asked for. | Low | Small to medium: write crashes to a table or a log file |
