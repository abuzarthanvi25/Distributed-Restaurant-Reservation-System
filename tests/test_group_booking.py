"""Group booking procedures (db/group_commands.sql), checked against the real MySQL (docker compose up -d).

    set -a; . ./.env; set +a
    .venv/bin/python -m unittest tests.test_group_booking -v        # from the repository root

Rules covered: creating a group holds the smallest table that fits the whole invited party; the hold becomes one
reservation when the organizer confirms, sized to the accepted headcount; concurrent confirmations give one
reservation; a confirmation racing with expiry has exactly one outcome; a member of competing groups (or of a
group and a solo booking) ends with one active booking; a hold nobody confirmed expires and frees its table;
repeating create and confirm returns the stored result.

The test creates its own customers and far-future slots and removes everything it created afterwards.
It needs the demo tables of db/migrations/003_seed_slots.sql (GatherSeat Pisa with 2, 4, 6 and 2 seats,
GatherSeat London with one 4-seater) and db/migrations/004_group_booking.sql.
"""

import json
import os
import threading
import time
import unittest
import uuid
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timedelta

import mysql.connector

DB_CONFIG = {
    "host": os.getenv("GATHERSEAT_DB_HOST", "127.0.0.1"),
    "port": int(os.getenv("GATHERSEAT_DB_PORT", "3307")),
    "user": os.getenv("GATHERSEAT_DB_USER", "gatherseat"),
    "password": os.environ["GATHERSEAT_DB_PASSWORD"],
    "database": "gatherseat",
    "connection_timeout": 10,
}
PISA, LONDON = 1, 2
RUN = uuid.uuid4().hex[:10]
PREFIX = f"group-test-{RUN}"


def connect():
    return mysql.connector.connect(**DB_CONFIG)


def call(proc, args):
    """Calls a procedure on its own connection. Returns the decoded JSON result, or the plain value."""
    conn = connect()
    try:
        cur = conn.cursor()
        cur.callproc(proc, args)
        rows = [row for result in cur.stored_results() for row in result.fetchall()]
        conn.commit()
        value = rows[0][0]
        if isinstance(value, (bytes, bytearray)):
            value = value.decode()
        try:
            return json.loads(value)
        except (TypeError, ValueError):
            return value
    finally:
        conn.close()


def call_rows(proc, args=()):
    conn = connect()
    try:
        cur = conn.cursor()
        cur.callproc(proc, args)
        rows = [row for result in cur.stored_results() for row in result.fetchall()]
        conn.commit()
        return rows
    finally:
        conn.close()


def query(sql, args=()):
    conn = connect()
    try:
        cur = conn.cursor()
        cur.execute(sql, args)
        return cur.fetchall()
    finally:
        conn.close()


def execute(sql, args=()):
    conn = connect()
    try:
        cur = conn.cursor()
        cur.execute(sql, args)
        conn.commit()
    finally:
        conn.close()


def rid(kind):
    return f"{kind}-{PREFIX}-{uuid.uuid4().hex[:10]}"


@unittest.skip("group procedures in db/group_commands.sql are stubs; remove this line when they are implemented")
class GroupBooking(unittest.TestCase):
    customers = []
    emails = {}
    slots = []

    @classmethod
    def setUpClass(cls):
        conn = connect()
        cur = conn.cursor()
        for i in range(12):
            email = f"{PREFIX}-{i}@example.test"
            cur.execute("INSERT INTO app_user (name, email, role) VALUES (%s, %s, 'CUSTOMER')",
                        (f"Group Test {i}", email))
            cls.customers.append(cur.lastrowid)
            cls.emails[cur.lastrowid] = email
        conn.commit()
        conn.close()
        caps = sorted(r[0] for r in query("SELECT capacity FROM dining_table WHERE restaurant_id = %s", (PISA,)))
        if caps != [2, 2, 4, 6]:
            raise unittest.SkipTest(f"Pisa tables are {caps}; apply db/migrations/003_seed_slots.sql first")

    @classmethod
    def tearDownClass(cls):
        conn = connect()
        cur = conn.cursor()
        ids = ",".join(str(c) for c in cls.customers) or "0"
        cur.execute(f"DELETE FROM notification WHERE user_id IN ({ids})")
        cur.execute(f"DELETE FROM command_result WHERE customer_id IN ({ids})")
        cur.execute(f"DELETE FROM table_allocation WHERE group_id IN "
                    f"(SELECT id FROM group_booking WHERE organizer_id IN ({ids}))")
        cur.execute(f"DELETE FROM table_allocation WHERE reservation_id IN "
                    f"(SELECT id FROM reservation WHERE customer_id IN ({ids}))")
        cur.execute(f"DELETE FROM group_member WHERE group_id IN "
                    f"(SELECT id FROM group_booking WHERE organizer_id IN ({ids}))")
        cur.execute(f"DELETE FROM group_booking WHERE organizer_id IN ({ids})")
        cur.execute(f"DELETE FROM reservation WHERE customer_id IN ({ids})")
        for slot in cls.slots:
            cur.execute("DELETE FROM restaurant_slot WHERE slot_id = %s", (slot,))
            cur.execute("DELETE FROM dining_slot WHERE id = %s", (slot,))
        cur.execute(f"DELETE FROM app_user WHERE id IN ({ids})")
        conn.commit()
        conn.close()

    # ---- helpers ----

    def new_slot(self, offered_by=(PISA, LONDON)):
        start = datetime(2043, 1, 1, 19) + timedelta(days=len(self.slots) * 2 + int(RUN[:4], 16) % 400)
        conn = connect()
        cur = conn.cursor()
        cur.execute("INSERT INTO dining_slot (starts_at, ends_at) VALUES (%s, %s)", (start, start + timedelta(hours=2)))
        slot = cur.lastrowid
        for restaurant in offered_by:
            cur.execute("INSERT INTO restaurant_slot (restaurant_id, slot_id) VALUES (%s, %s)", (restaurant, slot))
        conn.commit()
        conn.close()
        self.slots.append(slot)
        return slot

    def create(self, organizer, invitees, slot, restaurant=PISA, request_id=None):
        emails = sorted(self.emails[i] for i in invitees)
        return call("create_group", (request_id or rid("gcreate"), organizer, restaurant, slot, json.dumps(emails)))

    def respond(self, group, user, answer):
        return call("respond_group", (group, user, answer))

    def confirm(self, group, organizer, request_id=None):
        return call("confirm_group", (request_id or rid("gconfirm"), group, organizer))

    def book(self, customer, restaurant, slot, guests):
        return call("book_table", (rid("book"), customer, restaurant, slot, guests))

    def status(self, group):
        return query("SELECT status FROM group_booking WHERE id = %s", (group,))[0][0]

    def held_tables(self, slot):
        return query("SELECT COUNT(*) FROM table_allocation WHERE slot_id = %s", (slot,))[0][0]

    def capacity_of(self, table_id):
        return query("SELECT capacity FROM dining_table WHERE id = %s", (table_id,))[0][0]

    def group_of_three(self, slot, organizer_index=0):
        c = self.customers
        group = self.create(c[organizer_index], [c[organizer_index + 1], c[organizer_index + 2]], slot)
        self.assertEqual("GROUP_CREATED", group["code"], group)
        return group["group_id"]

    # ---- create ----

    def test_create_holds_the_smallest_table_for_the_whole_party(self):
        slot = self.new_slot()
        group = self.create(self.customers[0], [self.customers[1], self.customers[2]], slot)
        self.assertEqual("GROUP_CREATED", group["code"])
        self.assertEqual(4, self.capacity_of(group["table_id"]))          # three people: the 4-seater
        self.assertEqual("PENDING", self.status(group["group_id"]))
        self.assertEqual(1, self.held_tables(slot))
        members = dict(query("SELECT user_id, response FROM group_member WHERE group_id = %s", (group["group_id"],)))
        self.assertEqual({self.customers[0]: "ACCEPTED", self.customers[1]: "INVITED", self.customers[2]: "INVITED"},
                         members)

    def test_a_held_table_cannot_be_booked(self):
        slot = self.new_slot()
        self.group_of_three(slot)                                          # holds the 4-seater
        # three guests would have taken the 4-seater; now the 6-seater is the smallest free one that fits
        result = self.book(self.customers[5], PISA, slot, 3)
        self.assertEqual("CONFIRMED", result["code"])
        self.assertEqual(6, self.capacity_of(result["table_id"]))
        self.assertEqual("NO_TABLE", self.book(self.customers[6], LONDON, slot, 5)["code"])

    def test_unknown_invitee_leaves_no_trace(self):
        slot = self.new_slot()
        result = call("create_group", (rid("gcreate"), self.customers[0], PISA, slot,
                                       json.dumps([self.emails[self.customers[1]], "nobody@example.test"])))
        self.assertEqual("UNKNOWN_INVITEE", result["code"])
        self.assertEqual(0, self.held_tables(slot))

    def test_party_larger_than_any_table(self):
        slot = self.new_slot()
        invitees = [self.customers[i] for i in range(1, 8)]               # 8 people, the biggest table seats 6
        self.assertEqual("NO_TABLE", self.create(self.customers[0], invitees, slot)["code"])

    def test_slot_not_offered_or_in_the_past_is_refused(self):
        slot = self.new_slot(offered_by=(LONDON,))
        self.assertEqual("SLOT_UNAVAILABLE", self.create(self.customers[0], [self.customers[1]], slot, PISA)["code"])
        past = query("SELECT id FROM dining_slot WHERE starts_at < NOW() AND id IN "
                     "(SELECT slot_id FROM restaurant_slot WHERE restaurant_id = %s) LIMIT 1", (PISA,))
        if past:
            self.assertEqual("SLOT_UNAVAILABLE",
                             self.create(self.customers[0], [self.customers[1]], past[0][0])["code"])

    def test_inviting_yourself_or_twice_is_invalid(self):
        slot = self.new_slot()
        me = self.emails[self.customers[0]]
        other = self.emails[self.customers[1]]
        for emails in ([me, other], [other, other]):
            with self.assertRaises(mysql.connector.Error):
                call("create_group", (rid("gcreate"), self.customers[0], PISA, slot, json.dumps(sorted(emails))))
        self.assertEqual(0, self.held_tables(slot))

    def test_create_replay_returns_the_same_group(self):
        slot = self.new_slot()
        request_id = rid("gcreate")
        first = self.create(self.customers[0], [self.customers[1]], slot, request_id=request_id)
        again = self.create(self.customers[0], [self.customers[1]], slot, request_id=request_id)
        self.assertEqual(first, again)
        self.assertEqual(1, query("SELECT COUNT(*) FROM group_booking WHERE request_id = %s", (request_id,))[0][0])
        with self.assertRaises(mysql.connector.Error):                    # same id, different invitees
            self.create(self.customers[0], [self.customers[2]], slot, request_id=request_id)

    def test_organizer_with_a_booking_in_the_slot_is_refused(self):
        slot = self.new_slot()
        self.assertEqual("CONFIRMED", self.book(self.customers[0], PISA, slot, 2)["code"])
        self.assertEqual("MEMBER_SLOT_CONFLICT", self.create(self.customers[0], [self.customers[1]], slot)["code"])

    # ---- respond ----

    def test_respond_rules(self):
        slot = self.new_slot()
        c = self.customers
        group = self.group_of_three(slot)
        self.assertEqual({"code": "RESPONDED", "group_id": group, "response": "ACCEPTED"},
                         self.respond(group, c[1], "accept"))
        self.assertEqual("ACCEPTED", self.respond(group, c[1], "accept")["response"])      # repeating is safe
        self.assertEqual("DECLINED", self.respond(group, c[1], "decline")["response"])     # changing is allowed
        self.assertEqual("NOT_INVITED", self.respond(group, c[5], "accept")["code"])       # outsider
        self.assertEqual("NOT_INVITED", self.respond(group, c[0], "decline")["code"])      # the organizer
        with self.assertRaises(mysql.connector.Error):
            self.respond(group, c[1], "maybe")

    def test_respond_after_the_group_is_decided_is_closed(self):
        slot = self.new_slot()
        c = self.customers
        group = self.group_of_three(slot)
        self.respond(group, c[1], "accept")
        self.assertEqual("GROUP_CONFIRMED", self.confirm(group, c[0])["code"])
        self.assertEqual("GROUP_CLOSED", self.respond(group, c[2], "accept")["code"])
        self.assertEqual("GROUP_CLOSED", self.respond(group, c[1], "decline")["code"])

    def test_respond_after_the_deadline_is_expired(self):
        slot = self.new_slot()
        group = self.group_of_three(slot)
        execute("UPDATE group_booking SET deadline_at = NOW() - INTERVAL 1 MINUTE WHERE id = %s", (group,))
        self.assertEqual("GROUP_EXPIRED", self.respond(group, self.customers[1], "accept")["code"])

    # ---- confirm ----

    def test_confirm_makes_one_reservation_for_the_accepted_members(self):
        slot = self.new_slot()
        c = self.customers
        group = self.group_of_three(slot)
        self.respond(group, c[1], "accept")
        self.respond(group, c[2], "decline")
        confirmed = self.confirm(group, c[0])
        self.assertEqual("GROUP_CONFIRMED", confirmed["code"])
        self.assertEqual(2, confirmed["guests"])                           # organizer + the one who accepted
        reservation = query("SELECT customer_id, guests, status, table_id FROM reservation WHERE id = %s",
                            (confirmed["reservation_id"],))[0]
        self.assertEqual((c[0], 2, "CONFIRMED"), reservation[:3])
        # the hold became the reservation's allocation: still one allocation, still the 4-seater
        allocation = query("SELECT reservation_id, group_id, table_id FROM table_allocation WHERE slot_id = %s",
                           (slot,))
        self.assertEqual([(confirmed["reservation_id"], None, confirmed["table_id"])], allocation)
        self.assertEqual("CONFIRMED", self.status(group))

    def test_confirm_replay_and_second_request_return_the_same_reservation(self):
        slot = self.new_slot()
        group = self.group_of_three(slot)
        request_id = rid("gconfirm")
        first = self.confirm(group, self.customers[0], request_id)
        self.assertEqual(first, self.confirm(group, self.customers[0], request_id))
        other = self.confirm(group, self.customers[0], rid("gconfirm"))      # e.g. a double click with a new token
        self.assertEqual("GROUP_CONFIRMED", other["code"])
        self.assertEqual(first["reservation_id"], other["reservation_id"])
        self.assertEqual(1, query("SELECT COUNT(*) FROM reservation WHERE customer_id = %s AND slot_id = %s",
                                  (self.customers[0], slot))[0][0])

    def test_only_the_organizer_confirms_or_cancels(self):
        slot = self.new_slot()
        group = self.group_of_three(slot)
        self.assertEqual("NOT_ORGANIZER", self.confirm(group, self.customers[1])["code"])
        self.assertEqual("NOT_ORGANIZER", call("cancel_group", (group, self.customers[1]))["code"])
        self.assertEqual("PENDING", self.status(group))

    def test_concurrent_confirmations_give_one_reservation(self):
        slot = self.new_slot()
        group = self.group_of_three(slot)
        barrier = threading.Barrier(10)

        def confirm_once(_):
            barrier.wait(timeout=15)
            return self.confirm(group, self.customers[0])

        with ThreadPoolExecutor(10) as pool:
            results = list(pool.map(confirm_once, range(10)))
        self.assertEqual({"GROUP_CONFIRMED"}, {r["code"] for r in results})
        self.assertEqual(1, len({r["reservation_id"] for r in results}))
        self.assertEqual(1, query("SELECT COUNT(*) FROM reservation WHERE customer_id = %s AND slot_id = %s",
                                  (self.customers[0], slot))[0][0])
        self.assertEqual(1, self.held_tables(slot))

    def test_confirm_after_the_deadline_expires_the_group(self):
        slot = self.new_slot()
        group = self.group_of_three(slot)
        execute("UPDATE group_booking SET deadline_at = NOW() - INTERVAL 1 MINUTE WHERE id = %s", (group,))
        self.assertEqual("GROUP_EXPIRED", self.confirm(group, self.customers[0])["code"])
        self.assertEqual("EXPIRED", self.status(group))
        self.assertEqual(0, self.held_tables(slot))
        self.assertEqual("GROUP_CLOSED", self.confirm(group, self.customers[0])["code"])

    def test_confirmation_racing_with_expiry_has_exactly_one_outcome(self):
        slot = self.new_slot()
        c = self.customers
        outcomes = set()
        for attempt in range(8):
            group = self.create(c[0], [c[1]], slot)["group_id"]
            # the deadline is a whole second in the near future; both commands fire right at it
            deadline = int(time.time()) + 2
            execute("UPDATE group_booking SET deadline_at = FROM_UNIXTIME(%s) WHERE id = %s", (deadline, group))
            barrier = threading.Barrier(2)

            def confirm_it():
                barrier.wait(timeout=15)
                return self.confirm(group, c[0])

            def expire_it():
                barrier.wait(timeout=15)
                return call("expire_group", (group,))

            time.sleep(max(0.0, deadline - 0.03 - time.time()))
            with ThreadPoolExecutor(2) as pool:
                confirmed, expired = pool.submit(confirm_it), pool.submit(expire_it)
                confirmed, expired = confirmed.result(), expired.result()

            status = self.status(group)
            outcomes.add(status)
            reservations = query("SELECT COUNT(*) FROM reservation WHERE customer_id = %s AND slot_id = %s "
                                 "AND status = 'CONFIRMED'", (c[0], slot))[0][0]
            if status == "CONFIRMED":
                self.assertEqual("GROUP_CONFIRMED", confirmed["code"])
                self.assertEqual("NOOP", expired["code"])
                self.assertEqual(1, reservations)
                self.assertEqual(1, self.held_tables(slot))
                call("cancel_booking", (query("SELECT reservation_id FROM group_booking WHERE id = %s",
                                              (group,))[0][0], c[0]))
            else:
                self.assertEqual("EXPIRED", status)
                self.assertIn(confirmed["code"], ("GROUP_EXPIRED", "GROUP_CLOSED"))
                self.assertEqual(0, reservations)
                self.assertEqual(0, self.held_tables(slot))
        self.assertTrue(outcomes <= {"CONFIRMED", "EXPIRED"})

    # ---- one active booking per member ----

    def test_member_of_competing_groups_ends_with_one_seat(self):
        slot = self.new_slot()
        c = self.customers
        shared = c[5]
        a = self.create(c[0], [shared], slot)["group_id"]
        b = self.create(c[1], [shared], slot)["group_id"]
        barrier = threading.Barrier(2)

        def accept(group):
            barrier.wait(timeout=15)
            return self.respond(group, shared, "accept")

        with ThreadPoolExecutor(2) as pool:
            results = list(pool.map(accept, [a, b]))
        self.assertEqual(["MEMBER_SLOT_CONFLICT", "RESPONDED"], sorted(r["code"] for r in results))
        seats = query("SELECT COUNT(*) FROM group_member WHERE user_id = %s AND response = 'ACCEPTED'", (shared,))
        self.assertEqual(1, seats[0][0])

    def test_accepted_seat_blocks_a_solo_booking_and_a_second_group(self):
        slot = self.new_slot()
        c = self.customers
        group = self.create(c[0], [c[1]], slot)["group_id"]
        self.respond(group, c[1], "accept")
        self.assertEqual("MEMBER_SLOT_CONFLICT", self.book(c[1], PISA, slot, 2)["code"])
        self.assertEqual("MEMBER_SLOT_CONFLICT", self.book(c[0], LONDON, slot, 2)["code"])
        self.assertEqual("MEMBER_SLOT_CONFLICT", self.create(c[1], [c[2]], slot)["code"])
        # an invitation that was not accepted blocks nothing
        other = self.create(c[3], [c[4]], slot)["group_id"]
        self.assertEqual("CONFIRMED", self.book(c[4], PISA, slot, 2)["code"])
        self.assertEqual("MEMBER_SLOT_CONFLICT", self.respond(other, c[4], "accept")["code"])

    def test_an_existing_booking_blocks_accepting(self):
        slot = self.new_slot()
        c = self.customers
        self.assertEqual("CONFIRMED", self.book(c[1], LONDON, slot, 2)["code"])
        group = self.create(c[0], [c[1]], slot)["group_id"]
        self.assertEqual("MEMBER_SLOT_CONFLICT", self.respond(group, c[1], "accept")["code"])
        self.assertEqual("INVITED",
                         query("SELECT response FROM group_member WHERE group_id = %s AND user_id = %s",
                               (group, c[1]))[0][0])

    def test_confirmed_group_keeps_blocking_its_members(self):
        slot = self.new_slot()
        c = self.customers
        group = self.create(c[0], [c[1]], slot)["group_id"]
        self.respond(group, c[1], "accept")
        confirmed = self.confirm(group, c[0])
        self.assertEqual("MEMBER_SLOT_CONFLICT", self.book(c[1], LONDON, slot, 2)["code"])
        # cancelling the group's reservation cancels the group and frees the member
        self.assertEqual("CANCELLED", call("cancel_booking", (confirmed["reservation_id"], c[0])))
        self.assertEqual("CANCELLED", self.status(group))
        self.assertEqual("CONFIRMED", self.book(c[1], LONDON, slot, 2)["code"])

    # ---- cancel and expire ----

    def test_cancel_releases_the_table(self):
        slot = self.new_slot()
        c = self.customers
        group = self.group_of_three(slot)
        self.assertEqual({"code": "GROUP_CANCELLED", "group_id": group}, call("cancel_group", (group, c[0])))
        self.assertEqual(call("cancel_group", (group, c[0])), {"code": "GROUP_CANCELLED", "group_id": group})
        self.assertEqual("CANCELLED", self.status(group))
        self.assertEqual(0, self.held_tables(slot))
        self.assertEqual("GROUP_CLOSED", self.confirm(group, c[0])["code"])
        self.assertEqual("CONFIRMED", self.book(c[0], PISA, slot, 2)["code"])      # the organizer is free again

    def test_confirmed_group_cannot_be_cancelled_as_a_group(self):
        slot = self.new_slot()
        group = self.group_of_three(slot)
        self.confirm(group, self.customers[0])
        self.assertEqual("GROUP_CLOSED", call("cancel_group", (group, self.customers[0]))["code"])

    def test_expiry_releases_the_hold_and_the_members(self):
        slot = self.new_slot()
        c = self.customers
        group = self.group_of_three(slot)
        self.respond(group, c[1], "accept")
        self.assertEqual({"code": "NOOP", "status": "PENDING"}, call("expire_group", (group,)))   # not yet due
        execute("UPDATE group_booking SET deadline_at = NOW() - INTERVAL 1 MINUTE WHERE id = %s", (group,))
        self.assertIn((group,), call_rows("list_expired_groups"))
        self.assertEqual({"code": "GROUP_EXPIRED", "group_id": group}, call("expire_group", (group,)))
        self.assertEqual({"code": "NOOP", "status": "EXPIRED"}, call("expire_group", (group,)))   # repeating is safe
        self.assertNotIn((group,), call_rows("list_expired_groups"))
        self.assertEqual("EXPIRED", self.status(group))
        self.assertEqual(0, self.held_tables(slot))
        self.assertEqual("CONFIRMED", self.book(c[1], PISA, slot, 2)["code"])      # the accepted member is free again

    def test_expiry_never_touches_a_confirmed_group(self):
        slot = self.new_slot()
        group = self.group_of_three(slot)
        self.confirm(group, self.customers[0])
        execute("UPDATE group_booking SET deadline_at = NOW() - INTERVAL 1 MINUTE WHERE id = %s", (group,))
        self.assertEqual({"code": "NOOP", "status": "CONFIRMED"}, call("expire_group", (group,)))
        self.assertEqual(1, self.held_tables(slot))


if __name__ == "__main__":
    unittest.main()
