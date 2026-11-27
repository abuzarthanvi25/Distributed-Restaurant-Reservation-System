# Deliberately left out of scope (web auth task)

Items we noticed while building authentication, customer/manager roles, My Bookings and cancel, and chose **not** to do. For review at the end of the task. Each entry says why it was skipped and what would be needed. Updated at the end of every milestone.

Legend: **Risk** is the impact if it stays undone. **Effort** is a rough estimate.

## Security

| # | Item | Why skipped | Risk | Effort |
|---|---|---|---|---|
| S1 | **Login rate limiting / lockout.** Wrong passwords can be tried without limit. | Needs a counter store and a lockout policy decision. | Medium (brute force) | Small |
| S2 | **Secure cookie and HTTPS.** The session cookie is not marked `Secure`. | Local development runs on plain HTTP. `web.xml` has a comment where to add it. | High in production, none locally | Small plus TLS setup |
| S3 | **Anyone can register as a Manager** (the role picker you chose). | Chosen for the course demo. | High if ever deployed | Small: seed managers only, or add an invite code |
| S4 | **Per-user WebSocket identity.** The `/ws/events` handshake now needs a signed-in user (anonymous gets a redirect). But the endpoint does not know which user or role a connection belongs to, and `broadcast` sends to everyone. | Belongs to the notification feature. | Medium once real events are sent | Medium: `ServerEndpointConfig.Configurator` reading the `HttpSession` |
| S5 | **Password reset, email verification, change password.** | Not part of a basic auth flow. | Low for a demo | Medium to large (needs email) |
| S6 | **Account lockout of seed accounts / default dev password.** All 3 seed users share one known password (`GatherSeat#2026`). | Needed so the team can log in. | High if the seed is used outside development | Small: remove the hashes from the seed |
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
| D3 | **Group bookings, waiting lists, outbox table.** Not in the schema yet. | Other team members' scope. | None | Large |

## Architecture and integration

| # | Item | Why skipped | Risk | Effort |
|---|---|---|---|---|
| A1 | **Real Erlang worker for cancel.** The web app is tested against `tests/stub_cancel_consumer.py`. The cancel reply format is not yet agreed with the Erlang owner. We assumed `{request_id, code, reservation_id, message}` with codes CANCELLED, ALREADY_CANCELLED, REJECTED and UNSUPPORTED (the contract only shows the booking reply). `cancel_booking` has no request-id de-duplication, but it is idempotent (a repeat returns ALREADY_CANCELLED). | The worker is not ready. | Medium (integration surprises) | Depends on the worker |
| A2 | **Booking creation from the web UI.** Only viewing and cancelling are in this task. | Not requested. | None | Medium |
| A3 | **Deployment.** No Dockerfile for the web app, and the IntelliJ run configuration assumes context path `/`. Tomcat needs `GATHERSEAT_DB_PASSWORD` set by hand. | Infrastructure belongs to the persistence/deployment owner. | Low | Medium |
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
| C5 | **Stub consumer limits.** It handles `cancel` only, opens one MySQL connection per command, and uses the deprecated pika `BlockingConnection`. It is a development stand-in. | Replaced by the real worker later. | None | n/a |
| C6 | **Optional Erlang consumer, untracked.** `src/erlang-cancel-consumer/` is kept out of git until you decide. The DB-outage retry was only unit-tested, and the restaurant 2 queue was only checked with a rejected cancel. | Awaiting your decision. | None | Small once decided |

