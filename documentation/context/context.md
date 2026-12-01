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
