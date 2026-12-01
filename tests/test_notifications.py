"""Notifications written by the booking procedures, checked against the real MySQL (docker compose up -d).

    set -a; . ./.env; set +a
    .venv/bin/python -m unittest tests.test_notifications -v        # from the repository root

Rules covered: a notification exists exactly when the change it announces was committed (a refused booking and a
replay of a stored result add none), and booking and cancellation notify the customer.

The test creates its own customers and far-future slots and removes everything it created afterwards.
It needs the demo tables of db/migrations/003_seed_slots.sql (GatherSeat Pisa, GatherSeat London with one
4-seater) and the notification table of db/gatherseat_schema.sql.
"""

import json
import os
import unittest
import uuid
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
    return f"{kind}-notif-{RUN}-{uuid.uuid4().hex[:10]}"


class Notifications(unittest.TestCase):
    customers = []
    slots = []

    @classmethod
    def setUpClass(cls):
        conn = connect()
        cur = conn.cursor()
        for i in range(2):
            cur.execute("INSERT INTO app_user (name, email, role) VALUES (%s, %s, 'CUSTOMER')",
                        (f"Notif Test {i}", f"notif-{RUN}-{i}@example.test"))
            cls.customers.append(cur.lastrowid)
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
        cur.execute(f"DELETE FROM table_allocation WHERE reservation_id IN "
                    f"(SELECT id FROM reservation WHERE customer_id IN ({ids}))")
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

    def test_only_the_customer_is_told(self):
        a, b = self.customers
        slot = self.new_slot()
        call("book_table", (rid("book"), a, PISA, slot, 2))
        self.assertEqual(0, self.total(b))


if __name__ == "__main__":
    unittest.main()
