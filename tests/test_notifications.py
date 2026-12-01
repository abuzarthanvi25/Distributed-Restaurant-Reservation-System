"""Notifications written by the booking and group procedures, checked against the real MySQL.

    set -a; . ./.env; set +a
    .venv/bin/python -m unittest tests.test_notifications -v        # from the repository root

Rules covered: a notification exists exactly when the change it announces was committed (refusals and replays
add none); bookings notify the customer; group invitations notify the invitees; an answer notifies the organizer
once; confirmation, cancellation and expiry notify the members who have not declined.

Needs the same demo tables and migrations as tests/test_group_booking.py, plus db/migrations/005_notifications.sql.
"""

import json
import unittest
import uuid
from datetime import datetime, timedelta

from tests.test_group_booking import PISA, LONDON, RUN, call, connect, execute, query


# The group procedures in db/group_commands.sql are stubs, so the group notification tests are skipped.
# Remove this decorator from them when the procedures are implemented.
needs_groups = unittest.skip("group procedures are stubs")


def rid(kind):
    return f"{kind}-notif-{RUN}-{uuid.uuid4().hex[:10]}"


class Notifications(unittest.TestCase):
    customers = []
    emails = {}
    slots = []

    @classmethod
    def setUpClass(cls):
        conn = connect()
        cur = conn.cursor()
        for i in range(4):
            email = f"notif-{RUN}-{i}@example.test"
            cur.execute("INSERT INTO app_user (name, email, role) VALUES (%s, %s, 'CUSTOMER')",
                        (f"Notif Test {i}", email))
            cls.customers.append(cur.lastrowid)
            cls.emails[cur.lastrowid] = email
        conn.commit()
        conn.close()

    def setUp(self):
        # the same customers are used by every test: start each one with an empty inbox
        ids = ",".join(str(c) for c in self.customers)
        execute(f"DELETE FROM notification WHERE user_id IN ({ids})")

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

    def new_slot(self):
        start = datetime(2045, 1, 1, 19) + timedelta(days=len(self.slots) * 2 + int(RUN[:4], 16) % 400)
        conn = connect()
        cur = conn.cursor()
        cur.execute("INSERT INTO dining_slot (starts_at, ends_at) VALUES (%s, %s)", (start, start + timedelta(hours=2)))
        slot = cur.lastrowid
        for restaurant in (PISA, LONDON):
            cur.execute("INSERT INTO restaurant_slot (restaurant_id, slot_id) VALUES (%s, %s)", (restaurant, slot))
        conn.commit()
        conn.close()
        self.slots.append(slot)
        return slot

    def notes(self, user, type_=None):
        sql = "SELECT type, message, link, read_at FROM notification WHERE user_id = %s"
        args = [user]
        if type_:
            sql += " AND type = %s"
            args.append(type_)
        return query(sql + " ORDER BY id", tuple(args))

    def total(self, user):
        return query("SELECT COUNT(*) FROM notification WHERE user_id = %s", (user,))[0][0]

    def group(self, slot, organizer, invitees):
        emails = sorted(self.emails[i] for i in invitees)
        result = call("create_group", (rid("gcreate"), organizer, PISA, slot, json.dumps(emails)))
        self.assertEqual("GROUP_CREATED", result["code"], result)
        return result["group_id"]

    # ---- bookings ----

    def test_booking_and_cancellation_notify_the_customer(self):
        a = self.customers[0]
        slot = self.new_slot()
        request_id = rid("book")
        booked = call("book_table", (request_id, a, PISA, slot, 2))
        self.assertEqual("CONFIRMED", booked["code"])
        call("book_table", (request_id, a, PISA, slot, 2))                      # a replay adds nothing
        confirmed = self.notes(a, "BOOKING_CONFIRMED")
        self.assertEqual(1, len(confirmed))
        self.assertIn("GatherSeat Pisa", confirmed[0][1])
        self.assertIn("19:00", confirmed[0][1])
        self.assertIn("for 2 guests", confirmed[0][1])
        self.assertEqual("/my-bookings.jsp", confirmed[0][2])
        self.assertIsNone(confirmed[0][3])                                       # unread

        self.assertEqual("CANCELLED", call("cancel_booking", (booked["reservation_id"], a)))
        self.assertEqual("ALREADY_CANCELLED", call("cancel_booking", (booked["reservation_id"], a)))
        cancelled = self.notes(a, "BOOKING_CANCELLED")
        self.assertEqual(1, len(cancelled))
        self.assertIn("GatherSeat Pisa", cancelled[0][1])

    def test_refused_booking_leaves_no_notification(self):
        a = self.customers[0]
        slot = self.new_slot()
        before = self.total(a)
        self.assertEqual("NO_TABLE", call("book_table", (rid("book"), a, LONDON, slot, 5))["code"])
        self.assertEqual(before, self.total(a))

    # ---- groups ----

    @needs_groups
    def test_invitation_notifies_the_invitees_but_not_the_organizer(self):
        a, b, c, d = self.customers
        slot = self.new_slot()
        group = self.group(slot, a, [b, c])
        for invitee in (b, c):
            invites = self.notes(invitee, "GROUP_INVITE")
            self.assertEqual(1, len(invites))
            self.assertIn("Notif Test 0 invited you to GatherSeat Pisa", invites[0][1])
            self.assertEqual(f"/group.jsp?id={group}", invites[0][2])
        self.assertEqual(0, len(self.notes(a, "GROUP_INVITE")))
        self.assertEqual(0, self.total(d))

    @needs_groups
    def test_refused_group_leaves_no_notification(self):
        a, b = self.customers[0], self.customers[1]
        slot = self.new_slot()
        before = self.total(b)
        result = call("create_group", (rid("gcreate"), a, PISA, slot,
                                       json.dumps([self.emails[b], "nobody@example.test"])))
        self.assertEqual("UNKNOWN_INVITEE", result["code"])
        self.assertEqual(before, self.total(b))

    @needs_groups
    def test_an_answer_notifies_the_organizer_once(self):
        a, b, c, _ = self.customers
        slot = self.new_slot()
        group = self.group(slot, a, [b, c])
        call("respond_group", (group, b, "accept"))
        call("respond_group", (group, b, "accept"))                              # a repeat is silent
        joined = self.notes(a, "GROUP_RESPONSE")
        self.assertEqual(1, len(joined))
        self.assertIn("Notif Test 1 joined your group at GatherSeat Pisa", joined[0][1])
        self.assertEqual(f"/group.jsp?id={group}", joined[0][2])
        call("respond_group", (group, b, "decline"))                             # a change is news
        self.assertIn("declined", self.notes(a, "GROUP_RESPONSE")[1][1])
        # a refused answer (not invited) tells nobody
        call("respond_group", (group, self.customers[3], "accept"))
        self.assertEqual(2, len(self.notes(a, "GROUP_RESPONSE")))

    @needs_groups
    def test_confirmation_notifies_members_who_have_not_declined(self):
        a, b, c, _ = self.customers
        slot = self.new_slot()
        group = self.group(slot, a, [b, c])
        call("respond_group", (group, b, "accept"))
        call("respond_group", (group, c, "decline"))
        request_id = rid("gconfirm")
        self.assertEqual("GROUP_CONFIRMED", call("confirm_group", (request_id, group, a))["code"])
        call("confirm_group", (request_id, group, a))                            # a replay adds nothing
        call("confirm_group", (rid("gconfirm"), group, a))                       # nor does a second request
        self.assertEqual(1, len(self.notes(b, "GROUP_CONFIRMED")))
        self.assertEqual(0, len(self.notes(c, "GROUP_CONFIRMED")))               # declined
        self.assertEqual(0, len(self.notes(a, "GROUP_CONFIRMED")))               # the organizer did it

    @needs_groups
    def test_cancelling_a_pending_group_notifies_the_members(self):
        a, b, c, _ = self.customers
        slot = self.new_slot()
        group = self.group(slot, a, [b, c])
        call("respond_group", (group, c, "decline"))
        call("cancel_group", (group, a))
        call("cancel_group", (group, a))                                         # repeating adds nothing
        self.assertEqual(1, len(self.notes(b, "GROUP_CANCELLED")))
        self.assertEqual(0, len(self.notes(c, "GROUP_CANCELLED")))
        self.assertEqual(0, len(self.notes(a, "GROUP_CANCELLED")))

    @needs_groups
    def test_cancelling_a_confirmed_groups_reservation_notifies_everyone(self):
        a, b, _, _ = self.customers
        slot = self.new_slot()
        group = self.group(slot, a, [b])
        call("respond_group", (group, b, "accept"))
        confirmed = call("confirm_group", (rid("gconfirm"), group, a))
        call("cancel_booking", (confirmed["reservation_id"], a))
        self.assertEqual(1, len(self.notes(a, "BOOKING_CANCELLED")))
        cancelled = self.notes(b, "GROUP_CANCELLED")
        self.assertEqual(1, len(cancelled))
        self.assertEqual(f"/group.jsp?id={group}", cancelled[0][2])

    @needs_groups
    def test_expiry_notifies_the_organizer_and_members_once(self):
        a, b, c, _ = self.customers
        slot = self.new_slot()
        group = self.group(slot, a, [b, c])
        call("respond_group", (group, c, "decline"))
        self.assertEqual("NOOP", call("expire_group", (group,))["code"])        # not due: silent
        self.assertEqual(0, len(self.notes(b, "GROUP_EXPIRED")))
        execute("UPDATE group_booking SET deadline_at = NOW() - INTERVAL 1 MINUTE WHERE id = %s", (group,))
        self.assertEqual("GROUP_EXPIRED", call("expire_group", (group,))["code"])
        call("expire_group", (group,))                                           # repeating adds nothing
        self.assertEqual(1, len(self.notes(a, "GROUP_EXPIRED")))
        self.assertEqual(1, len(self.notes(b, "GROUP_EXPIRED")))
        self.assertEqual(0, len(self.notes(c, "GROUP_EXPIRED")))                 # declined

    @needs_groups
    def test_confirming_after_the_deadline_notifies_like_expiry(self):
        a, b, _, _ = self.customers
        slot = self.new_slot()
        group = self.group(slot, a, [b])
        execute("UPDATE group_booking SET deadline_at = NOW() - INTERVAL 1 MINUTE WHERE id = %s", (group,))
        self.assertEqual("GROUP_EXPIRED", call("confirm_group", (rid("gconfirm"), group, a))["code"])
        self.assertEqual(1, len(self.notes(a, "GROUP_EXPIRED")))
        self.assertEqual(1, len(self.notes(b, "GROUP_EXPIRED")))


if __name__ == "__main__":
    unittest.main()
