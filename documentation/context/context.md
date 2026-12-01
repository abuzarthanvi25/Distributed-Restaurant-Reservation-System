# GatherSeat: project context

## Course
- **Course:** Distributed Systems and Middleware Technologies
- **Programme:** Laurea Magistrale in Artificial Intelligence and Data Engineering (AIDE), first year
- **University:** University of Pisa
- **Project requirement (per the course description):** a working distributed software system; technology choices must be justified at the project presentation, and the project theme is refined with the teacher.

## Subject
GatherSeat is a distributed restaurant reservation system. It supports ordinary bookings, group confirmations and waiting lists, prevents double bookings, and recovers safely from worker crashes.

## What the system must do

**Customers**
- Register, log in, search restaurants and see availability.
- Book and cancel a table, and view their bookings.
- Create group bookings: invite members, collect their responses, and confirm before a deadline.
- Join a waiting list and receive offers when a table is released.
- Receive in-app notifications and see availability and booking status update live.

**Managers**
- Manage restaurants, tables, dining slots and reservations.

**Booking rules**
- Each reservation uses one table; the smallest available table that fits the party is chosen.
- A group hold expires at its deadline if the group has not confirmed; membership is fixed during the hold.
- A released table goes to the earliest compatible waiting-list entry.

**Group bookings (as built)**

> **Status: the SQL and Erlang logic are stubs.** The schema (`group_booking`, `group_member`, `table_allocation.group_id`), the Java layer (`/api/groups`, `GroupDao`, request parsers) and the UI (booking panel option, `group.jsp`, My bookings section) are in place. The procedures in `db/group_commands.sql`, the worker's `gw_group` and `gw_expiry` and the group wrappers in `gw_db` refuse every group command (REJECTED, "Group bookings are not implemented") and sweep nothing. The rules below are the design the rest assumes. The full previous implementation is in git history (`01d36ea`, `cdbf7b3`, `3048b08`). `book_table` and `cancel_booking` have no group logic at the moment.

- The organizer picks a restaurant and slot and invites other registered customers by email. Creating the group holds the smallest free table that fits invitees + 1 (`table_allocation` row with `group_id`, so a hold and a booking can never overlap).
- The hold lasts 15 minutes (`create_group`, constant `c_hold_minutes`). Invitees accept or decline. The organizer confirms, or cancels and releases the table. Nobody else can confirm.
- Confirming turns the hold into one `reservation` owned by the organizer, with `guests` equal to the accepted headcount (organizer included). Members who did not accept are left out. The table is sized at creation and is not re-picked.
- Membership is fixed. A decline only changes the final headcount.
- A seat accepted in a group (pending and before its deadline, or confirmed) counts as the member's booking for that slot. `member_slot_busy` checks it in `book_table`, `create_group` and `respond_group`, always under the member's `app_user` row lock. Invitations alone block nothing.
- `confirm_group` and `expire_group` both decide under the `group_booking` row lock, so a confirmation racing with expiry has one outcome. A confirmation after the deadline expires the group itself. Repeating a confirmation (even with a new request id) returns the same reservation.
- Expiry is not a command. `gw_expiry` in the Erlang worker lists pending groups past their deadline (`list_expired_groups`) every few seconds and calls `expire_group` for each, so deadlines survive a worker restart.
- Cancelling a confirmed group's reservation (`cancel_booking`) also cancels the group and frees its members.
- Commands: `group_create`, `group_respond`, `group_confirm`, `group_cancel` (see `messaging/contract.json`). Tables: `group_booking`, `group_member`. Schema change for old volumes: `db/migrations/004_group_booking.sql`.

**Notifications (as built)**
- The stored procedures insert a row in `notification` in the same transaction as the change they announce, so a notification exists exactly when the change committed. Refusals (rolled back) and replays of a stored result add none. The web app only lists them and marks them read (`/api/notifications`).
- Who is told: the customer on `BOOKING_CONFIRMED` and `BOOKING_CANCELLED`; each invitee on `GROUP_INVITE`; the organizer on `GROUP_RESPONSE` (only when an answer changes); members who have not declined on `GROUP_CONFIRMED`, `GROUP_CANCELLED` (organizer cancels the pending group, or cancels the confirmed reservation) and `GROUP_EXPIRED` (the organizer too). Nobody is told about their own group action.
- `notification.user_id` has no foreign key on purpose: the check would lock the user's row after the group row and could deadlock with a command that holds the user row (lock order: user, then group).
- The bell polls every 15 seconds while the page is visible, shows the unread count, and marks the list read when opened. Schema change for old volumes: `db/migrations/005_notifications.sql`.

## Correctness requirements
- No table is allocated twice for the same slot.
- A member cannot have two active bookings at the same time, even across restaurants.
- Repeating a request returns its stored result without repeating the booking.
- A timeout means the outcome is unknown; the user can check or retry with the same request ID.
- Deadlines and pending work survive restarts, and expired holds are handled after a restart.
- Duplicate or stale update events are ignored.
- No new booking is confirmed while the database is unreachable.
- The system recovers safely from a worker crash, including a crash after a booking was committed.

## Scope boundaries
- Fixed, non-overlapping dining slots; one table per reservation.
- Fixed group membership during a hold.
- No payments, no joined tables, no multi-restaurant booking packages.
- Recovery is required for worker crashes; full machine or database failover is out of scope.

## Required demonstration
1. 100 requests competing for one table result in exactly one allocation.
2. Concurrent group confirmations result in one final reservation.
3. A confirmation racing with expiry results in one valid outcome.
4. One member in competing groups ends up with one active booking.
5. Waiting-list promotion is fair.
6. A worker crash after a commit is followed by a safe retry.
7. After a restart, pending events are delivered eventually without duplicate effects.
