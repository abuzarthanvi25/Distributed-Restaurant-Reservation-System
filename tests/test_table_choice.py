"""Choosing a table (migration 008: book_table_at, group_create_at), checked against the real MySQL.

    set -a; . ./.env; set +a
    .venv/bin/python -m unittest tests.test_table_choice -v        # from the repository root

Covered: a chosen table is booked; a NULL table behaves like book_table (same request fingerprint);
a table that is taken, too small or of another restaurant is refused with TABLE_TAKEN / TABLE_UNSUITABLE;
and many customers racing for the same table, with single bookings and group holds at the same time,
never give the table to more than one of them.

The test creates its own customers and far-future slots and removes everything it created afterwards.
It works with or without the floor-plan demo (db/seed_floor_demo.sql) loaded.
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
PISA, LONDON = 1, 2
RUN = uuid.uuid4().hex[:10]
PREFIX = f"choice-test-{RUN}"
CUSTOMERS = 14
RACE_ROUNDS = 10
RACERS = 6            # per round: 4 single bookings and 2 group holds for the same table


def connect():
    return mysql.connector.connect(**DB_CONFIG)


def call(proc, args):
    """Calls a procedure on its own connection and returns the decoded JSON result."""
    conn = connect()
    try:
        cur = conn.cursor()
        cur.callproc(proc, args)
        rows = [row for result in cur.stored_results() for row in result.fetchall()]
        conn.commit()
        value = rows[0][0]
        if isinstance(value, (bytes, bytearray)):
            value = value.decode()
        return json.loads(value)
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


def rid():
    return f"{PREFIX}-{uuid.uuid4().hex[:12]}"


class TableChoice(unittest.TestCase):
    customers = []
    emails = []
    slots = []

    @classmethod
    def setUpClass(cls):
        found = query("SELECT COUNT(*) FROM information_schema.ROUTINES WHERE ROUTINE_SCHEMA = DATABASE() "
                      "AND ROUTINE_NAME IN ('book_table_at', 'group_create_at')")[0][0]
        if found != 2:
            raise unittest.SkipTest("apply db/migrations/008_table_choice.sql first")
        conn = connect()
        cur = conn.cursor()
        for i in range(CUSTOMERS):
            email = f"{PREFIX}-{i}@example.test"
            cur.execute("INSERT INTO app_user (name, email, role) VALUES (%s, %s, 'CUSTOMER')",
                        (f"Choice Test {i}", email))
            cls.customers.append(cur.lastrowid)
            cls.emails.append(email)
        conn.commit()
        conn.close()
        tables = query("SELECT id, capacity FROM dining_table WHERE restaurant_id = %s ORDER BY capacity, id", (PISA,))
        cls.two_seater = next(t for t, cap in tables if cap == 2)
        cls.four_seater = next(t for t, cap in tables if cap >= 4)
        cls.london_table = query("SELECT id FROM dining_table WHERE restaurant_id = %s LIMIT 1", (LONDON,))[0][0]

    @classmethod
    def tearDownClass(cls):
        if not cls.customers:
            return
        conn = connect()
        cur = conn.cursor()
        ids = ",".join(str(c) for c in cls.customers)
        groups = f"SELECT id FROM group_booking WHERE organizer_id IN ({ids})"
        cur.execute("SELECT COUNT(*) FROM information_schema.TABLES "
                    "WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'event_outbox'")
        if cur.fetchone()[0] > 0:
            cur.execute(f"DELETE FROM event_outbox WHERE CAST(payload->>'$.group_id' AS UNSIGNED) IN ({groups})")
        cur.execute(f"DELETE FROM notification WHERE user_id IN ({ids})")
        cur.execute(f"DELETE FROM command_result WHERE customer_id IN ({ids})")
        cur.execute(f"DELETE FROM table_allocation WHERE group_id IN ({groups})")
        cur.execute(f"DELETE FROM table_allocation WHERE reservation_id IN "
                    f"(SELECT id FROM reservation WHERE customer_id IN ({ids}))")
        cur.execute(f"DELETE FROM group_member WHERE group_id IN ({groups})")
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
        start = datetime(2042, 1, 1, 19) + timedelta(days=len(self.slots) * 2 + int(RUN[:4], 16) % 400)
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

    def book(self, customer, slot, guests, table, request_id=None, restaurant=PISA):
        return call("book_table_at", (request_id or rid(), customer, restaurant, slot, guests, table))

    def group(self, organizer, slot, invitee_emails, table):
        return call("group_create_at", (rid(), organizer, PISA, slot, json.dumps(invitee_emails), table))

    def allocations(self, table, slot):
        return query("SELECT COUNT(*) FROM table_allocation WHERE table_id = %s AND slot_id = %s", (table, slot))[0][0]

    # ---- tests ----

    def test_chosen_table_is_booked(self):
        slot = self.new_slot()
        # the 4-seater is not what "smallest free table" would give two guests
        result = self.book(self.customers[0], slot, 2, self.four_seater)
        self.assertEqual("CONFIRMED", result["code"])
        self.assertEqual(self.four_seater, result["table_id"])

    def test_repeat_returns_stored_result_and_other_table_is_a_new_request(self):
        slot = self.new_slot()
        request_id = rid()
        first = self.book(self.customers[1], slot, 2, self.two_seater, request_id)
        self.assertEqual(first, self.book(self.customers[1], slot, 2, self.two_seater, request_id))
        with self.assertRaises(mysql.connector.Error) as refused:
            self.book(self.customers[1], slot, 2, self.four_seater, request_id)
        self.assertIn("reused", str(refused.exception))

    def test_null_table_keeps_the_book_table_fingerprint(self):
        slot = self.new_slot()
        request_id = rid()
        first = call("book_table", (request_id, self.customers[2], PISA, slot, 2))
        self.assertEqual("CONFIRMED", first["code"])
        self.assertEqual(first, self.book(self.customers[2], slot, 2, None, request_id))

    def test_unsuitable_tables_are_refused(self):
        slot = self.new_slot()
        self.assertEqual("TABLE_UNSUITABLE", self.book(self.customers[3], slot, 3, self.two_seater)["code"])
        self.assertEqual("TABLE_UNSUITABLE", self.book(self.customers[3], slot, 2, self.london_table)["code"])
        self.assertEqual("TABLE_UNSUITABLE", self.book(self.customers[3], slot, 2, 999999999)["code"])
        self.assertEqual(0, self.allocations(self.two_seater, slot))

    def test_taken_table_is_refused_for_bookings_and_groups(self):
        slot = self.new_slot()
        self.assertEqual("CONFIRMED", self.book(self.customers[4], slot, 2, self.four_seater)["code"])
        self.assertEqual("TABLE_TAKEN", self.book(self.customers[5], slot, 2, self.four_seater)["code"])
        self.assertEqual("TABLE_TAKEN", self.group(self.customers[6], slot, [self.emails[7]], self.four_seater)["code"])
        self.assertEqual(1, self.allocations(self.four_seater, slot))

    def test_group_hold_gets_the_chosen_table(self):
        slot = self.new_slot()
        result = self.group(self.customers[8], slot, [self.emails[9]], self.four_seater)
        self.assertEqual("GROUP_CREATED", result["code"])
        held = query("SELECT table_id FROM group_booking WHERE id = %s", (result["group_id"],))[0][0]
        self.assertEqual(self.four_seater, held)

    def test_racing_for_one_table_never_gives_it_twice(self):
        racers = self.customers[:RACERS]
        invitees = self.emails[RACERS:RACERS + 2]
        for _ in range(RACE_ROUNDS):
            slot = self.new_slot()
            start = threading.Barrier(RACERS)

            def race(i):
                start.wait(timeout=15)
                if i < 4:
                    return self.book(racers[i], slot, 2, self.four_seater)["code"]
                return self.group(racers[i], slot, [invitees[i - 4]], self.four_seater)["code"]

            with ThreadPoolExecutor(max_workers=RACERS) as pool:
                codes = list(pool.map(race, range(RACERS)))

            winners = [c for c in codes if c in ("CONFIRMED", "GROUP_CREATED")]
            self.assertEqual(1, len(winners), codes)
            self.assertEqual(["TABLE_TAKEN"] * (RACERS - 1), [c for c in codes if c not in winners], codes)
            self.assertEqual(1, self.allocations(self.four_seater, slot), codes)


if __name__ == "__main__":
    unittest.main()
