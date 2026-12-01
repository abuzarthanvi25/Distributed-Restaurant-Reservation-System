"""Booking rules of the book_table procedure, checked against the real MySQL (docker compose up -d).

    set -a; . ./.env; set +a
    .venv/bin/python -m unittest tests.test_booking_rules -v        # from the repository root

Rules covered: the smallest free table that fits is chosen, a member has one active booking per slot across
restaurants, slots that are not offered or already started are refused, a repeated request returns the stored
result, and concurrent requests never double-book a table or a member.

The test creates its own customers and far-future slots and removes everything it created afterwards.
It needs the demo tables of db/migrations/003_seed_slots.sql (GatherSeat Pisa with 2, 4, 6 and 2 seats,
GatherSeat London with one 4-seater) and the booking rules of db/migrations/002_booking_rules.sql.
Set GATHERSEAT_BOOK_PROC to run the same checks against a differently named copy of the procedure.
"""

import json
import os
import threading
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
BOOK = os.getenv("GATHERSEAT_BOOK_PROC", "book_table")
PISA, LONDON = 1, 2
RUN = uuid.uuid4().hex[:10]
PREFIX = f"rules-test-{RUN}"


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


class BookingRules(unittest.TestCase):
    customers = []
    slots = []

    @classmethod
    def setUpClass(cls):
        conn = connect()
        cur = conn.cursor()
        for i in range(10):
            cur.execute(
                "INSERT INTO app_user (name, email, role) VALUES (%s, %s, 'CUSTOMER')",
                (f"Rules Test {i}", f"{PREFIX}-{i}@example.test"),
            )
            cls.customers.append(cur.lastrowid)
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

    def new_slot(self, offered_by=(PISA, LONDON), when=None):
        start = when or datetime(2041, 1, 1, 19) + timedelta(days=len(self.slots) * 2 + int(RUN[:4], 16) % 400)
        conn = connect()
        cur = conn.cursor()
        cur.execute("INSERT INTO dining_slot (starts_at, ends_at) VALUES (%s, %s)",
                    (start, start + timedelta(hours=2)))
        slot = cur.lastrowid
        for restaurant in offered_by:
            cur.execute("INSERT INTO restaurant_slot (restaurant_id, slot_id) VALUES (%s, %s)", (restaurant, slot))
        conn.commit()
        conn.close()
        self.slots.append(slot)
        return slot

    def book(self, customer, restaurant, slot, guests, request_id=None):
        return call(BOOK, (request_id or f"{PREFIX}-{uuid.uuid4().hex[:12]}", customer, restaurant, slot, guests))

    def capacity_of(self, result):
        return query("SELECT capacity FROM dining_table WHERE id = %s", (result["table_id"],))[0][0]

    # ---- tests ----

    def test_smallest_free_table_is_chosen(self):
        slot = self.new_slot()
        c = self.customers
        results = [self.book(c[i], PISA, slot, 2) for i in range(4)]
        self.assertEqual(["CONFIRMED"] * 4, [r["code"] for r in results])
        # tables for 2 guests: the two 2-seaters first, then the 4-seater, then the 6-seater
        self.assertEqual([2, 2, 4, 6], [self.capacity_of(r) for r in results])
        self.assertEqual("NO_TABLE", self.book(c[4], PISA, slot, 2)["code"])

    def test_three_guests_get_the_four_seater(self):
        slot = self.new_slot()
        result = self.book(self.customers[0], PISA, slot, 3)
        self.assertEqual("CONFIRMED", result["code"])
        self.assertEqual(4, self.capacity_of(result))

    def test_party_larger_than_any_table(self):
        slot = self.new_slot()
        self.assertEqual("NO_TABLE", self.book(self.customers[0], LONDON, slot, 5)["code"])
        self.assertEqual("NO_TABLE", self.book(self.customers[0], PISA, slot, 7)["code"])

    def test_member_cannot_hold_two_bookings_in_one_slot_across_restaurants(self):
        slot = self.new_slot()
        member = self.customers[0]
        first = self.book(member, PISA, slot, 2)
        self.assertEqual("CONFIRMED", first["code"])
        self.assertEqual("MEMBER_SLOT_CONFLICT", self.book(member, LONDON, slot, 2)["code"])
        self.assertEqual("MEMBER_SLOT_CONFLICT", self.book(member, PISA, slot, 2)["code"])
        # another slot is fine, and cancelling frees the slot again
        self.assertEqual("CONFIRMED", self.book(member, LONDON, self.new_slot(), 2)["code"])
        self.assertEqual("CANCELLED", call("cancel_booking", (first["reservation_id"], member)))
        self.assertEqual("CONFIRMED", self.book(member, LONDON, slot, 2)["code"])

    def test_slot_not_offered_or_already_started(self):
        member = self.customers[0]
        only_pisa = self.new_slot(offered_by=(PISA,))
        self.assertEqual("SLOT_UNAVAILABLE", self.book(member, LONDON, only_pisa, 2)["code"])
        past = self.new_slot(when=datetime.now() - timedelta(days=2))
        self.assertEqual("SLOT_UNAVAILABLE", self.book(member, PISA, past, 2)["code"])
        self.assertEqual("SLOT_UNAVAILABLE", self.book(member, PISA, 999999999, 2)["code"])

    def test_repeated_request_returns_the_stored_result(self):
        slot = self.new_slot()
        member = self.customers[0]
        request_id = f"{PREFIX}-replay"
        first = self.book(member, PISA, slot, 2, request_id)
        again = self.book(member, PISA, slot, 2, request_id)
        self.assertEqual(first, again)
        self.assertEqual(1, query("SELECT COUNT(*) FROM reservation WHERE request_id = %s", (request_id,))[0][0])
        with self.assertRaises(mysql.connector.Error):          # same id, different parameters
            self.book(member, PISA, slot, 3, request_id)

    def test_refusal_leaves_no_trace_and_can_be_retried(self):
        slot = self.new_slot()
        member = self.customers[0]
        request_id = f"{PREFIX}-retry"
        self.assertEqual("NO_TABLE", self.book(member, LONDON, slot, 5, request_id)["code"])
        self.assertEqual(0, query("SELECT COUNT(*) FROM command_result WHERE request_id = %s", (request_id,))[0][0])

    def test_concurrent_bookings_for_one_table_give_exactly_one_confirmation(self):
        slot = self.new_slot()                                    # London has a single 4-seater
        barrier = threading.Barrier(8)

        def attempt(customer):
            barrier.wait(timeout=15)
            return self.book(customer, LONDON, slot, 4)["code"]

        with ThreadPoolExecutor(max_workers=8) as pool:
            codes = list(pool.map(attempt, self.customers[:8]))
        self.assertEqual(1, codes.count("CONFIRMED"), codes)
        self.assertEqual(7, codes.count("NO_TABLE"), codes)
        self.assertEqual(1, query("SELECT COUNT(*) FROM table_allocation WHERE slot_id = %s", (slot,))[0][0])

    def test_concurrent_bookings_by_one_member_in_two_restaurants_give_one_confirmation(self):
        for _ in range(5):
            slot = self.new_slot()
            member = self.customers[9]
            barrier = threading.Barrier(2)

            def attempt(restaurant):
                barrier.wait(timeout=15)
                return self.book(member, restaurant, slot, 2)["code"]

            with ThreadPoolExecutor(max_workers=2) as pool:
                codes = sorted(pool.map(attempt, [PISA, LONDON]))
            self.assertEqual(["CONFIRMED", "MEMBER_SLOT_CONFLICT"], codes)
            self.assertEqual(1, query("SELECT COUNT(*) FROM reservation WHERE customer_id = %s AND slot_id = %s "
                                      "AND status = 'CONFIRMED'", (member, slot))[0][0])


if __name__ == "__main__":
    unittest.main()
