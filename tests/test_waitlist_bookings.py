"""Waiting-list persistence, atomic offers, FIFO promotion, and concurrency tests against MySQL 8.4.

Requires MySQL initialized with db/gatherseat_schema.sql + db/booking_commands.sql
(or upgraded through db/migrations/006_waiting_lists.sql) and db/sample_data.sql.

Run:
    $env:GATHERSEAT_DB_PASSWORD = "<password>"
    python -m unittest tests.test_waitlist_bookings -v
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
    "password": os.environ.get("GATHERSEAT_DB_PASSWORD", ""),
    "database": os.getenv("GATHERSEAT_DB_NAME", "gatherseat"),
    "connection_timeout": 10,
}

PISA, LONDON = 1, 2
RUN = uuid.uuid4().hex[:10]
PREFIX = f"wl-test-{RUN}"


def connect():
    if not DB_CONFIG["password"]:
        raise unittest.SkipTest("GATHERSEAT_DB_PASSWORD is not set")
    return mysql.connector.connect(**DB_CONFIG)


def call(proc, args):
    for attempt in range(4):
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
        except mysql.connector.errors.InternalError as err:
            if err.errno not in (1205, 1213) or attempt == 3:
                raise
            time.sleep(0.025 * (2 ** attempt))
        finally:
            conn.close()


def cancel_reservation(reservation_id, customer_id):
    for attempt in range(4):
        conn = connect()
        try:
            cur = conn.cursor()
            cur.callproc("cancel_booking", (reservation_id, customer_id))
            rows = [row for result in cur.stored_results() for row in result.fetchall()]
            conn.commit()
            value = rows[0][0]
            if isinstance(value, (bytes, bytearray)):
                value = value.decode()
            return {"code": value}
        except mysql.connector.errors.InternalError as err:
            if err.errno not in (1205, 1213) or attempt == 3:
                raise
            time.sleep(0.025 * (2 ** attempt))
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


class WaitlistBookingTests(unittest.TestCase):
    customers = []
    emails = []
    slots = []

    @classmethod
    def setUpClass(cls):
        conn = connect()
        cur = conn.cursor()
        for i in range(9):
            email = f"{PREFIX}-{i}@example.test"
            cur.execute(
                "INSERT INTO app_user (name, email, role) VALUES (%s, %s, 'CUSTOMER')",
                (f"Waitlist Test {i}", email),
            )
            cls.customers.append(cur.lastrowid)
            cls.emails.append(email)
        conn.commit()
        conn.close()

        london_caps = sorted(
            r[0] for r in query("SELECT capacity FROM dining_table WHERE restaurant_id = %s", (LONDON,))
        )
        pisa_caps = sorted(
            r[0] for r in query("SELECT capacity FROM dining_table WHERE restaurant_id = %s", (PISA,))
        )
        if london_caps != [4]:
            raise unittest.SkipTest(f"London tables are {london_caps}; expected [4] from sample_data.sql")
        if pisa_caps != [2, 2, 4, 6]:
            raise unittest.SkipTest(f"Pisa tables are {pisa_caps}; expected [2, 2, 4, 6] from sample_data.sql")

    @classmethod
    def tearDownClass(cls):
        if not cls.customers:
            return
        conn = connect()
        cur = conn.cursor()
        ids = ",".join(str(c) for c in cls.customers)
        cur.execute(
            "SELECT COUNT(*) FROM information_schema.TABLES "
            "WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'event_outbox'"
        )
        if cur.fetchone()[0] > 0:
            cur.execute(
                f"DELETE FROM event_outbox WHERE CAST(payload->>'$.group_id' AS UNSIGNED) IN "
                f"(SELECT id FROM group_booking WHERE organizer_id IN ({ids}))"
            )
        cur.execute(
            f"DELETE FROM table_allocation WHERE offer_id IN "
            f"(SELECT id FROM waitlist_offer WHERE customer_id IN ({ids}))"
        )
        cur.execute(
            f"DELETE FROM table_allocation WHERE group_id IN "
            f"(SELECT id FROM group_booking WHERE organizer_id IN ({ids}))"
        )
        cur.execute(
            f"DELETE FROM table_allocation WHERE reservation_id IN "
            f"(SELECT id FROM reservation WHERE customer_id IN ({ids}))"
        )
        cur.execute(f"DELETE FROM command_result WHERE customer_id IN ({ids})")
        cur.execute(f"DELETE FROM waitlist_offer WHERE customer_id IN ({ids})")
        cur.execute(f"DELETE FROM waitlist_entry WHERE customer_id IN ({ids})")
        cur.execute(
            f"DELETE FROM group_member WHERE group_id IN "
            f"(SELECT id FROM group_booking WHERE organizer_id IN ({ids}))"
        )
        cur.execute(f"DELETE FROM group_booking WHERE organizer_id IN ({ids})")
        cur.execute(f"DELETE FROM reservation WHERE customer_id IN ({ids})")
        cur.execute(f"DELETE FROM notification WHERE user_id IN ({ids})")
        if cls.slots:
            sids = ",".join(str(s) for s in cls.slots)
            cur.execute(f"DELETE FROM restaurant_slot WHERE slot_id IN ({sids})")
            cur.execute(f"DELETE FROM dining_slot WHERE id IN ({sids})")
        cur.execute(f"DELETE FROM app_user WHERE id IN ({ids})")
        conn.commit()
        conn.close()

    def make_slot(self, restaurants=(PISA, LONDON), past=False):
        if past:
            start = datetime.now() - timedelta(days=5, hours=len(self.slots) + 1)
        else:
            start = datetime.now() + timedelta(days=260 + len(self.slots))
        start = start.replace(minute=0, second=0, microsecond=0)
        end = start + timedelta(hours=2)
        conn = connect()
        try:
            cur = conn.cursor()
            cur.execute("INSERT INTO dining_slot (starts_at, ends_at) VALUES (%s, %s)", (start, end))
            slot_id = cur.lastrowid
            for rest in restaurants:
                cur.execute(
                    "INSERT INTO restaurant_slot (restaurant_id, slot_id) VALUES (%s, %s)",
                    (rest, slot_id),
                )
            conn.commit()
            self.slots.append(slot_id)
            return slot_id
        finally:
            conn.close()

    def req(self, tag):
        return f"{PREFIX}-{tag}-{uuid.uuid4().hex[:8]}"

    def test_waitlist_join_validations_and_idempotency(self):
        past_slot = self.make_slot(past=True)
        r_past = call("waitlist_join", (self.req("past"), self.customers[0], LONDON, past_slot, 2))
        self.assertEqual("SLOT_UNAVAILABLE", r_past["code"])

        pisa_only_slot = self.make_slot(restaurants=(PISA,))
        r_unoffered = call("waitlist_join", (self.req("unoff"), self.customers[0], LONDON, pisa_only_slot, 2))
        self.assertEqual("SLOT_UNAVAILABLE", r_unoffered["code"])

        slot = self.make_slot()
        # No 5-seat table exists at London
        r_big = call("waitlist_join", (self.req("big"), self.customers[0], LONDON, slot, 5))
        self.assertEqual("NO_COMPATIBLE_TABLE", r_big["code"])

        # Table is free -> TABLE_AVAILABLE (provisional default)
        r_free = call("waitlist_join", (self.req("free"), self.customers[0], LONDON, slot, 2))
        self.assertEqual("TABLE_AVAILABLE", r_free["code"])

        # Fill London's 4-seat table with customer 0
        b = call("book_table", (self.req("fill"), self.customers[0], LONDON, slot, 2))
        self.assertEqual("CONFIRMED", b["code"])

        # Customer 0 already has a booking in this slot -> MEMBER_SLOT_CONFLICT
        r_self = call("waitlist_join", (self.req("self"), self.customers[0], LONDON, slot, 2))
        self.assertEqual("MEMBER_SLOT_CONFLICT", r_self["code"])

        # Customer 1 books Pisa -> also MEMBER_SLOT_CONFLICT when joining London waitlist
        b_pisa = call("book_table", (self.req("pisa"), self.customers[1], PISA, slot, 2))
        self.assertEqual("CONFIRMED", b_pisa["code"])
        r_cross = call("waitlist_join", (self.req("cross"), self.customers[1], LONDON, slot, 2))
        self.assertEqual("MEMBER_SLOT_CONFLICT", r_cross["code"])

        # Customer 2 has an accepted pending group at Pisa -> MEMBER_SLOT_CONFLICT on London waitlist
        g = call("group_create", (self.req("grp"), self.customers[2], PISA, slot, json.dumps([self.emails[3]])))
        self.assertEqual("GROUP_CREATED", g["code"])
        r_grp_conf = call("waitlist_join", (self.req("gconf"), self.customers[2], LONDON, slot, 2))
        self.assertEqual("MEMBER_SLOT_CONFLICT", r_grp_conf["code"])

        # Customer 4 joins London waitlist -> WAITLIST_JOINED + replay idempotency + mismatch rejection
        join_req = self.req("join4")
        j1 = call("waitlist_join", (join_req, self.customers[4], LONDON, slot, 3))
        self.assertEqual("WAITLIST_JOINED", j1["code"])
        self.assertEqual(3, j1["guests"])
        self.assertEqual(1, j1["position"])

        j_replay = call("waitlist_join", (join_req, self.customers[4], LONDON, slot, 3))
        self.assertEqual(j1, j_replay)

        with self.assertRaises(mysql.connector.errors.DatabaseError) as ctx:
            call("waitlist_join", (join_req, self.customers[4], LONDON, slot, 4))
        self.assertIn("Request ID reused with different parameters", str(ctx.exception))

        # Different request_id for same customer/restaurant/slot -> ALREADY_ON_WAITLIST
        j_dup = call("waitlist_join", (self.req("join4-dup"), self.customers[4], LONDON, slot, 2))
        self.assertEqual("ALREADY_ON_WAITLIST", j_dup["code"])

        count = query(
            "SELECT COUNT(*) FROM waitlist_entry WHERE customer_id = %s AND restaurant_id = %s AND slot_id = %s",
            (self.customers[4], LONDON, slot),
        )[0][0]
        self.assertEqual(1, count)

    def test_fifo_capacity_matching_and_skipping_conflicted_waiters(self):
        # Part A: Pisa has tables [2, 2, 4, 6]. Fill all four.
        slot = self.make_slot()
        b_2a = call("book_table", (self.req("p2a"), self.customers[0], PISA, slot, 2))
        b_2b = call("book_table", (self.req("p2b"), self.customers[1], PISA, slot, 2))
        b_4 = call("book_table", (self.req("p4"), self.customers[2], PISA, slot, 4))
        b_6 = call("book_table", (self.req("p6"), self.customers[3], PISA, slot, 6))
        for res in (b_2a, b_2b, b_4, b_6):
            self.assertEqual("CONFIRMED", res["code"])

        # Three waiters join in FIFO order: 6 guests (c4), 4 guests (c5), 2 guests (c6)
        w6 = call("waitlist_join", (self.req("w6"), self.customers[4], PISA, slot, 6))
        time.sleep(0.01)
        w4 = call("waitlist_join", (self.req("w4"), self.customers[5], PISA, slot, 4))
        time.sleep(0.01)
        w2 = call("waitlist_join", (self.req("w2"), self.customers[6], PISA, slot, 2))
        self.assertEqual("WAITLIST_JOINED", w6["code"])
        self.assertEqual("WAITLIST_JOINED", w4["code"])
        self.assertEqual("WAITLIST_JOINED", w2["code"])

        # Release the 4-seat table: w6 (6 > 4) must stay WAITING, w4 (4 <= 4) gets OFFERED, w2 stays WAITING
        c4 = cancel_reservation(b_4["reservation_id"], self.customers[2])
        self.assertEqual("CANCELLED", c4["code"])

        statuses = dict(
            query(
                "SELECT id, status FROM waitlist_entry WHERE id IN (%s, %s, %s)",
                (w6["entry_id"], w4["entry_id"], w2["entry_id"]),
            )
        )
        self.assertEqual("WAITING", statuses[w6["entry_id"]])
        self.assertEqual("OFFERED", statuses[w4["entry_id"]])
        self.assertEqual("WAITING", statuses[w2["entry_id"]])

        offers_w4 = query(
            "SELECT id, table_id, status FROM waitlist_offer WHERE entry_id = %s",
            (w4["entry_id"],),
        )
        self.assertEqual(1, len(offers_w4))
        offer_w4_id, offer_w4_table, offer_w4_status = offers_w4[0]
        self.assertEqual("OFFERED", offer_w4_status)
        self.assertEqual(b_4["table_id"], offer_w4_table)

        alloc = query(
            "SELECT reservation_id, group_id, offer_id FROM table_allocation WHERE table_id = %s AND slot_id = %s",
            (b_4["table_id"], slot),
        )
        self.assertEqual([(None, None, offer_w4_id)], alloc)

        notif_count = query(
            "SELECT COUNT(*) FROM notification WHERE user_id = %s AND type = 'WAITLIST_OFFER'",
            (self.customers[5],),
        )[0][0]
        self.assertGreaterEqual(notif_count, 1)

        # Release the 6-seat table: w6 now fits and must receive the offer!
        c6 = cancel_reservation(b_6["reservation_id"], self.customers[3])
        self.assertEqual("CANCELLED", c6["code"])
        st_w6 = query("SELECT status FROM waitlist_entry WHERE id = %s", (w6["entry_id"],))[0][0]
        self.assertEqual("OFFERED", st_w6)

        # Part B: Skipping a waiter who acquired a cross-restaurant booking after joining
        slot2 = self.make_slot()
        b_lon = call("book_table", (self.req("lon"), self.customers[0], LONDON, slot2, 2))
        self.assertEqual("CONFIRMED", b_lon["code"])
        wa = call("waitlist_join", (self.req("wa"), self.customers[1], LONDON, slot2, 2))
        time.sleep(0.01)
        wb = call("waitlist_join", (self.req("wb"), self.customers[2], LONDON, slot2, 2))
        self.assertEqual("WAITLIST_JOINED", wa["code"])
        self.assertEqual("WAITLIST_JOINED", wb["code"])

        # Customer 1 (wa) now books Pisa for the same slot
        b_pisa = call("book_table", (self.req("pisa-c1"), self.customers[1], PISA, slot2, 2))
        self.assertEqual("CONFIRMED", b_pisa["code"])

        # London cancels -> wa must be skipped (left WAITING), wb gets the offer
        c_lon = cancel_reservation(b_lon["reservation_id"], self.customers[0])
        self.assertEqual("CANCELLED", c_lon["code"])

        st_ab = dict(
            query("SELECT id, status FROM waitlist_entry WHERE id IN (%s, %s)", (wa["entry_id"], wb["entry_id"]))
        )
        self.assertEqual("WAITING", st_ab[wa["entry_id"]])
        self.assertEqual("OFFERED", st_ab[wb["entry_id"]])

    def test_exclusive_offer_blocks_bookings_and_cross_restaurant_conflicts(self):
        slot = self.make_slot()
        b_lon = call("book_table", (self.req("lon"), self.customers[0], LONDON, slot, 4))
        self.assertEqual("CONFIRMED", b_lon["code"])
        w = call("waitlist_join", (self.req("w1"), self.customers[1], LONDON, slot, 2))
        self.assertEqual("WAITLIST_JOINED", w["code"])

        cancel_reservation(b_lon["reservation_id"], self.customers[0])
        offer_id = query("SELECT id FROM waitlist_offer WHERE entry_id = %s", (w["entry_id"],))[0][0]

        # Another customer cannot steal the held London table via ordinary or group booking
        steal_ord = call("book_table", (self.req("steal-ord"), self.customers[2], LONDON, slot, 2))
        self.assertEqual("NO_TABLE", steal_ord["code"])
        steal_grp = call(
            "group_create",
            (self.req("steal-grp"), self.customers[2], LONDON, slot, json.dumps([self.emails[3]])),
        )
        self.assertEqual("NO_TABLE", steal_grp["code"])

        # Customer 1 holding the unexpired London offer cannot book or create/accept a group at Pisa
        cross_ord = call("book_table", (self.req("x-ord"), self.customers[1], PISA, slot, 2))
        self.assertEqual("MEMBER_SLOT_CONFLICT", cross_ord["code"])
        cross_grp = call(
            "group_create",
            (self.req("x-grp"), self.customers[1], PISA, slot, json.dumps([self.emails[4]])),
        )
        self.assertEqual("MEMBER_SLOT_CONFLICT", cross_grp["code"])

        # Customer 3 invites Customer 1 to a group at Pisa -> Customer 1 accepting must get MEMBER_SLOT_CONFLICT
        g_pisa = call(
            "group_create",
            (self.req("gpisa"), self.customers[3], PISA, slot, json.dumps([self.emails[1]])),
        )
        self.assertEqual("GROUP_CREATED", g_pisa["code"])
        r_acc = call("group_respond", (self.req("gacc"), self.customers[1], PISA, g_pisa["group_id"], "accept"))
        self.assertEqual("MEMBER_SLOT_CONFLICT", r_acc["code"])

        # Backdate London offer deadline into the past -> overdue offer no longer blocks Pisa booking
        execute(
            "UPDATE waitlist_offer SET deadline_at = NOW(6) - INTERVAL 1 MINUTE WHERE id = %s",
            (offer_id,),
        )
        pisa_after = call("book_table", (self.req("pisa-after"), self.customers[1], PISA, slot, 2))
        self.assertEqual("CONFIRMED", pisa_after["code"])

    def test_offer_accept_converts_allocation_atomically_and_is_idempotent(self):
        slot = self.make_slot()
        b = call("book_table", (self.req("b"), self.customers[0], LONDON, slot, 4))
        self.assertEqual("CONFIRMED", b["code"])
        w = call("waitlist_join", (self.req("w"), self.customers[1], LONDON, slot, 3))
        self.assertEqual("WAITLIST_JOINED", w["code"])
        cancel_reservation(b["reservation_id"], self.customers[0])

        offer_id, table_id = query(
            "SELECT id, table_id FROM waitlist_offer WHERE entry_id = %s", (w["entry_id"],)
        )[0]

        # Unauthorized user cannot respond
        r_unauth = call("waitlist_respond", (self.req("unauth"), self.customers[2], LONDON, offer_id, "accept"))
        self.assertEqual("OFFER_NOT_FOUND", r_unauth["code"])

        # Owner accepts -> atomic conversion to CONFIRMED reservation
        acc_req = self.req("acc")
        r_acc = call("waitlist_respond", (acc_req, self.customers[1], LONDON, offer_id, "accept"))
        self.assertEqual("OFFER_ACCEPTED", r_acc["code"])
        self.assertEqual(offer_id, r_acc["offer_id"])
        self.assertEqual(w["entry_id"], r_acc["entry_id"])
        self.assertEqual(table_id, r_acc["table_id"])
        res_id = r_acc["reservation_id"]
        self.assertIsNotNone(res_id)

        # Verify DB invariants
        self.assertEqual(
            [("ACCEPTED", res_id)],
            query("SELECT status, reservation_id FROM waitlist_offer WHERE id = %s", (offer_id,)),
        )
        self.assertEqual(
            [("ACCEPTED",)],
            query("SELECT status FROM waitlist_entry WHERE id = %s", (w["entry_id"],)),
        )
        self.assertEqual(
            [("CONFIRMED", 3, self.customers[1])],
            query("SELECT status, guests, customer_id FROM reservation WHERE id = %s", (res_id,)),
        )
        self.assertEqual(
            [(res_id, None, None)],
            query(
                "SELECT reservation_id, group_id, offer_id FROM table_allocation WHERE table_id = %s AND slot_id = %s",
                (table_id, slot),
            ),
        )
        conf_notifs = query(
            "SELECT COUNT(*) FROM notification WHERE user_id = %s AND type = 'WAITLIST_ACCEPTED'",
            (self.customers[1],),
        )[0][0]
        self.assertGreaterEqual(conf_notifs, 1)

        # Replay idempotency & parameter mismatch
        self.assertEqual(r_acc, call("waitlist_respond", (acc_req, self.customers[1], LONDON, offer_id, "accept")))
        with self.assertRaises(mysql.connector.errors.DatabaseError) as ctx:
            call("waitlist_respond", (acc_req, self.customers[1], LONDON, offer_id, "decline"))
        self.assertIn("Request ID reused with different parameters", str(ctx.exception))

        # New request on already-accepted offer -> OFFER_CLOSED; expire -> ACCEPTED (no-op)
        r_closed = call("waitlist_respond", (self.req("closed"), self.customers[1], LONDON, offer_id, "decline"))
        self.assertEqual("OFFER_CLOSED", r_closed["code"])
        r_exp = call("waitlist_expire", (offer_id, LONDON))
        self.assertEqual("ACCEPTED", r_exp["code"])
        self.assertIsNone(r_exp["promoted_offer_id"])

    def test_decline_leave_and_expire_close_permanently_and_cascade_fifo(self):
        slot = self.make_slot()
        b = call("book_table", (self.req("b"), self.customers[0], LONDON, slot, 4))
        self.assertEqual("CONFIRMED", b["code"])

        # Five waiters join in strict FIFO order: c1, c2, c3, c4, c5
        entries = []
        for idx in range(1, 6):
            res = call("waitlist_join", (self.req(f"w{idx}"), self.customers[idx], LONDON, slot, 2))
            self.assertEqual("WAITLIST_JOINED", res["code"])
            entries.append(res["entry_id"])
            time.sleep(0.01)

        # Waiter c5 leaves while still WAITING -> CANCELLED, no promotion
        leave5_req = self.req("leave5")
        r_unauth = call("waitlist_leave", (self.req("l-unauth"), self.customers[1], LONDON, entries[4]))
        self.assertEqual("WAITLIST_NOT_FOUND", r_unauth["code"])
        r_l5 = call("waitlist_leave", (leave5_req, self.customers[5], LONDON, entries[4]))
        self.assertEqual("WAITLIST_LEFT", r_l5["code"])
        # Replay idempotency
        self.assertEqual(r_l5, call("waitlist_leave", (leave5_req, self.customers[5], LONDON, entries[4])))
        # Second leave with new request_id -> WAITLIST_CLOSED
        r_l5_again = call("waitlist_leave", (self.req("leave5-2"), self.customers[5], LONDON, entries[4]))
        self.assertEqual("WAITLIST_CLOSED", r_l5_again["code"])

        # Cancel booking -> c1 gets offer_1
        cancel_reservation(b["reservation_id"], self.customers[0])
        offer1 = query("SELECT id FROM waitlist_offer WHERE entry_id = %s", (entries[0],))[0][0]

        # c1 declines -> c1 closes permanently, c2 gets offer_2
        r_dec = call("waitlist_respond", (self.req("dec1"), self.customers[1], LONDON, offer1, "decline"))
        self.assertEqual("OFFER_DECLINED", r_dec["code"])
        self.assertEqual([("DECLINED",)], query("SELECT status FROM waitlist_offer WHERE id = %s", (offer1,)))
        self.assertEqual([("CANCELLED",)], query("SELECT status FROM waitlist_entry WHERE id = %s", (entries[0],)))
        offer2 = query("SELECT id FROM waitlist_offer WHERE entry_id = %s", (entries[1],))[0][0]
        self.assertEqual([("OFFERED",)], query("SELECT status FROM waitlist_offer WHERE id = %s", (offer2,)))

        # c2 calls waitlist_leave while OFFERED -> offer_2 becomes DECLINED, c2 CANCELLED, c3 gets offer_3
        r_l2 = call("waitlist_leave", (self.req("leave2"), self.customers[2], LONDON, entries[1]))
        self.assertEqual("WAITLIST_LEFT", r_l2["code"])
        self.assertEqual([("DECLINED",)], query("SELECT status FROM waitlist_offer WHERE id = %s", (offer2,)))
        self.assertEqual([("CANCELLED",)], query("SELECT status FROM waitlist_entry WHERE id = %s", (entries[1],)))
        offer3 = query("SELECT id FROM waitlist_offer WHERE entry_id = %s", (entries[2],))[0][0]
        self.assertEqual([("OFFERED",)], query("SELECT status FROM waitlist_offer WHERE id = %s", (offer3,)))

        # c3's offer expires -> c3 closes as EXPIRED, c4 gets offer_4
        execute("UPDATE waitlist_offer SET deadline_at = NOW(6) - INTERVAL 5 SECOND WHERE id = %s", (offer3,))
        r_exp = call("waitlist_expire", (offer3, LONDON))
        self.assertEqual("EXPIRED", r_exp["code"])
        offer4 = r_exp["promoted_offer_id"]
        self.assertIsNotNone(offer4)
        self.assertEqual([("EXPIRED",)], query("SELECT status FROM waitlist_offer WHERE id = %s", (offer3,)))
        self.assertEqual([("EXPIRED",)], query("SELECT status FROM waitlist_entry WHERE id = %s", (entries[2],)))
        self.assertEqual([(entries[3], "OFFERED")], query("SELECT entry_id, status FROM waitlist_offer WHERE id = %s", (offer4,)))
        exp_notifs = query(
            "SELECT COUNT(*) FROM notification WHERE user_id = %s AND type = 'WAITLIST_EXPIRED'",
            (self.customers[3],),
        )[0][0]
        self.assertGreaterEqual(exp_notifs, 1)

    def test_promotion_triggered_from_all_group_release_paths(self):
        # 1. group_cancel triggers promotion
        slot1 = self.make_slot()
        g1 = call("group_create", (self.req("gc1"), self.customers[0], LONDON, slot1, json.dumps([self.emails[1]])))
        self.assertEqual("GROUP_CREATED", g1["code"])
        w1 = call("waitlist_join", (self.req("wg1"), self.customers[2], LONDON, slot1, 2))
        self.assertEqual("WAITLIST_JOINED", w1["code"])
        rc1 = call("group_cancel", (self.req("gcan1"), self.customers[0], LONDON, g1["group_id"]))
        self.assertEqual("GROUP_CANCELLED", rc1["code"])
        self.assertEqual([("OFFERED",)], query("SELECT status FROM waitlist_entry WHERE id = %s", (w1["entry_id"],)))

        # 2. group_expire triggers promotion
        slot2 = self.make_slot()
        g2 = call("group_create", (self.req("gc2"), self.customers[0], LONDON, slot2, json.dumps([self.emails[1]])))
        self.assertEqual("GROUP_CREATED", g2["code"])
        w2 = call("waitlist_join", (self.req("wg2"), self.customers[2], LONDON, slot2, 2))
        self.assertEqual("WAITLIST_JOINED", w2["code"])
        execute("UPDATE group_booking SET deadline_at = NOW(6) - INTERVAL 1 MINUTE WHERE id = %s", (g2["group_id"],))
        re2 = call("group_expire", (g2["group_id"], LONDON))
        self.assertEqual("EXPIRED", re2["code"])
        self.assertEqual([("OFFERED",)], query("SELECT status FROM waitlist_entry WHERE id = %s", (w2["entry_id"],)))

        # 3. group_respond('decline') triggers promotion
        slot3 = self.make_slot()
        g3 = call("group_create", (self.req("gc3"), self.customers[0], LONDON, slot3, json.dumps([self.emails[1]])))
        self.assertEqual("GROUP_CREATED", g3["code"])
        w3 = call("waitlist_join", (self.req("wg3"), self.customers[2], LONDON, slot3, 2))
        self.assertEqual("WAITLIST_JOINED", w3["code"])
        rd3 = call("group_respond", (self.req("gdec3"), self.customers[1], LONDON, g3["group_id"], "decline"))
        self.assertEqual("RESPONDED", rd3["code"])
        self.assertEqual([("OFFERED",)], query("SELECT status FROM waitlist_entry WHERE id = %s", (w3["entry_id"],)))

        # Phase 2 guardrail: NO waitlist_changed rows written into event_outbox
        has_outbox = query(
            "SELECT COUNT(*) FROM information_schema.TABLES "
            "WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'event_outbox'"
        )[0][0]
        if has_outbox > 0:
            wl_outbox = query(
                "SELECT COUNT(*) FROM event_outbox WHERE routing_key LIKE '%waitlist%'"
            )[0][0]
            self.assertEqual(0, wl_outbox)

    def test_concurrent_offer_accept_and_expire_race(self):
        # 5 iterations: overdue offer where accept (lazy expire) races waitlist_expire
        for i in range(5):
            slot = self.make_slot()
            b = call("book_table", (self.req(f"b-exp-{i}"), self.customers[0], LONDON, slot, 4))
            self.assertEqual("CONFIRMED", b["code"])
            w1 = call("waitlist_join", (self.req(f"w1-exp-{i}"), self.customers[1], LONDON, slot, 2))
            time.sleep(0.005)
            w2 = call("waitlist_join", (self.req(f"w2-exp-{i}"), self.customers[2], LONDON, slot, 2))
            cancel_reservation(b["reservation_id"], self.customers[0])
            offer1 = query("SELECT id FROM waitlist_offer WHERE entry_id = %s", (w1["entry_id"],))[0][0]
            execute("UPDATE waitlist_offer SET deadline_at = NOW(6) - INTERVAL 1 SECOND WHERE id = %s", (offer1,))

            barrier = threading.Barrier(2)

            def do_accept():
                barrier.wait()
                return call("waitlist_respond", (self.req(f"acc-exp-{i}"), self.customers[1], LONDON, offer1, "accept"))

            def do_expire():
                barrier.wait()
                return call("waitlist_expire", (offer1, LONDON))

            with ThreadPoolExecutor(max_workers=2) as pool:
                f1 = pool.submit(do_accept)
                f2 = pool.submit(do_expire)
                r_acc, r_exp = f1.result(), f2.result()

            self.assertIn(r_acc["code"], ("OFFER_EXPIRED", "OFFER_CLOSED"))
            self.assertIn(r_exp["code"], ("EXPIRED",))
            # Offer 1 expired; Waiter 2 promoted cleanly; exactly 1 allocation on London table
            self.assertEqual([("EXPIRED",)], query("SELECT status FROM waitlist_offer WHERE id = %s", (offer1,)))
            self.assertEqual([("OFFERED",)], query("SELECT status FROM waitlist_entry WHERE id = %s", (w2["entry_id"],)))
            allocs = query(
                "SELECT reservation_id, group_id, offer_id FROM table_allocation WHERE slot_id = %s",
                (slot,),
            )
            self.assertEqual(1, len(allocs))
            self.assertIsNone(allocs[0][0])
            self.assertIsNone(allocs[0][1])
            self.assertIsNotNone(allocs[0][2])

        # 5 iterations: active offer where accept races decline -> single consistent outcome
        for i in range(5):
            slot = self.make_slot()
            b = call("book_table", (self.req(f"b-ad-{i}"), self.customers[0], LONDON, slot, 4))
            w1 = call("waitlist_join", (self.req(f"w1-ad-{i}"), self.customers[1], LONDON, slot, 2))
            time.sleep(0.005)
            w2 = call("waitlist_join", (self.req(f"w2-ad-{i}"), self.customers[2], LONDON, slot, 2))
            cancel_reservation(b["reservation_id"], self.customers[0])
            offer1 = query("SELECT id FROM waitlist_offer WHERE entry_id = %s", (w1["entry_id"],))[0][0]

            barrier = threading.Barrier(2)

            def do_accept_live():
                barrier.wait()
                return call("waitlist_respond", (self.req(f"accl-{i}"), self.customers[1], LONDON, offer1, "accept"))

            def do_decline_live():
                barrier.wait()
                return call("waitlist_respond", (self.req(f"decl-{i}"), self.customers[1], LONDON, offer1, "decline"))

            with ThreadPoolExecutor(max_workers=2) as pool:
                f1 = pool.submit(do_accept_live)
                f2 = pool.submit(do_decline_live)
                ra, rd = f1.result(), f2.result()

            codes = {ra["code"], rd["code"]}
            self.assertIn(codes, ({"OFFER_ACCEPTED", "OFFER_CLOSED"}, {"OFFER_DECLINED", "OFFER_CLOSED"}))
            allocs = query("SELECT reservation_id, offer_id FROM table_allocation WHERE slot_id = %s", (slot,))
            self.assertEqual(1, len(allocs))
            if "OFFER_ACCEPTED" in codes:
                self.assertIsNotNone(allocs[0][0])
                self.assertIsNone(allocs[0][1])
                self.assertEqual([("WAITING",)], query("SELECT status FROM waitlist_entry WHERE id = %s", (w2["entry_id"],)))
            else:
                self.assertIsNone(allocs[0][0])
                self.assertIsNotNone(allocs[0][1])
                self.assertEqual([("OFFERED",)], query("SELECT status FROM waitlist_entry WHERE id = %s", (w2["entry_id"],)))

    def test_concurrent_ordinary_booking_and_waitlist_accept_cross_restaurant(self):
        for i in range(5):
            slot = self.make_slot()
            b = call("book_table", (self.req(f"bx-{i}"), self.customers[0], LONDON, slot, 4))
            w = call("waitlist_join", (self.req(f"wx-{i}"), self.customers[1], LONDON, slot, 2))
            cancel_reservation(b["reservation_id"], self.customers[0])
            offer_id = query("SELECT id FROM waitlist_offer WHERE entry_id = %s", (w["entry_id"],))[0][0]

            barrier = threading.Barrier(2)

            def do_accept_london():
                barrier.wait()
                return call("waitlist_respond", (self.req(f"acx-{i}"), self.customers[1], LONDON, offer_id, "accept"))

            def do_book_pisa():
                barrier.wait()
                return call("book_table", (self.req(f"bkx-{i}"), self.customers[1], PISA, slot, 2))

            with ThreadPoolExecutor(max_workers=2) as pool:
                fa = pool.submit(do_accept_london)
                fb = pool.submit(do_book_pisa)
                ra, rb = fa.result(), fb.result()

            self.assertEqual("OFFER_ACCEPTED", ra["code"])
            self.assertEqual("MEMBER_SLOT_CONFLICT", rb["code"])
            confirmed = query(
                "SELECT COUNT(*) FROM reservation WHERE customer_id = %s AND slot_id = %s AND status = 'CONFIRMED'",
                (self.customers[1], slot),
            )[0][0]
            self.assertEqual(1, confirmed)

    def test_concurrent_cancel_promotion_and_ordinary_booking_race(self):
        for i in range(5):
            slot = self.make_slot()
            b = call("book_table", (self.req(f"br-{i}"), self.customers[0], LONDON, slot, 4))
            w = call("waitlist_join", (self.req(f"wr-{i}"), self.customers[1], LONDON, slot, 2))
            self.assertEqual("WAITLIST_JOINED", w["code"])

            barrier = threading.Barrier(2)

            def do_cancel():
                barrier.wait()
                return cancel_reservation(b["reservation_id"], self.customers[0])

            def do_steal():
                barrier.wait()
                return call("book_table", (self.req(f"sr-{i}"), self.customers[2], LONDON, slot, 2))

            with ThreadPoolExecutor(max_workers=2) as pool:
                fc = pool.submit(do_cancel)
                fs = pool.submit(do_steal)
                rc, rs = fc.result(), fs.result()

            self.assertEqual("CANCELLED", rc["code"])
            self.assertEqual("NO_TABLE", rs["code"])
            self.assertEqual([("OFFERED",)], query("SELECT status FROM waitlist_entry WHERE id = %s", (w["entry_id"],)))
            allocs = query("SELECT reservation_id, offer_id FROM table_allocation WHERE slot_id = %s", (slot,))
            self.assertEqual(1, len(allocs))
            self.assertIsNone(allocs[0][0])
            self.assertIsNotNone(allocs[0][1])

    def test_rollback_leaves_no_orphaned_offer_or_allocation(self):
        slot = self.make_slot()
        b = call("book_table", (self.req("rb-b"), self.customers[0], LONDON, slot, 4))
        w = call("waitlist_join", (self.req("rb-w"), self.customers[1], LONDON, slot, 2))
        table_id = b["table_id"]

        conn = connect()
        try:
            cur = conn.cursor()
            cur.execute("START TRANSACTION")
            cur.execute(
                "SELECT restaurant_id FROM restaurant_slot WHERE restaurant_id = %s AND slot_id = %s FOR UPDATE",
                (LONDON, slot),
            )
            cur.fetchall()
            cur.execute("DELETE FROM table_allocation WHERE reservation_id = %s", (b["reservation_id"],))
            cur.execute("CALL waitlist_promote_table(%s, %s, %s, @out_offer_id)", (LONDON, slot, table_id))
            cur.execute("SELECT @out_offer_id")
            out_offer_id = cur.fetchone()[0]
            self.assertIsNotNone(out_offer_id)
            conn.rollback()
        finally:
            conn.close()

        # Everything promoted inside the rolled-back transaction must vanish cleanly
        self.assertEqual([("WAITING",)], query("SELECT status FROM waitlist_entry WHERE id = %s", (w["entry_id"],)))
        self.assertEqual([(0,)], query("SELECT COUNT(*) FROM waitlist_offer WHERE entry_id = %s", (w["entry_id"],)))
        self.assertEqual(
            [(b["reservation_id"], None, None)],
            query(
                "SELECT reservation_id, group_id, offer_id FROM table_allocation WHERE table_id = %s AND slot_id = %s",
                (table_id, slot),
            ),
        )

    def test_waitlist_recovery_queries_match_contract(self):
        slot = self.make_slot()
        b = call("book_table", (self.req("rec-b"), self.customers[0], LONDON, slot, 4))
        w = call("waitlist_join", (self.req("rec-w"), self.customers[1], LONDON, slot, 2))
        cancel_reservation(b["reservation_id"], self.customers[0])

        open_offers = [
            row[0]
            for row in query(
                "SELECT id FROM waitlist_offer WHERE restaurant_id = %s AND status = 'OFFERED'",
                (LONDON,),
            )
        ]
        offer_id = query("SELECT id FROM waitlist_offer WHERE entry_id = %s", (w["entry_id"],))[0][0]
        self.assertIn(offer_id, open_offers)

        row = query(
            "SELECT status, GREATEST(0, TIMESTAMPDIFF(MICROSECOND, NOW(6), deadline_at) DIV 1000) "
            "FROM waitlist_offer WHERE id = %s AND restaurant_id = %s",
            (offer_id, LONDON),
        )[0]
        self.assertEqual("OFFERED", row[0])
        self.assertGreater(row[1], 0)
        self.assertLessEqual(row[1], 10 * 60 * 1000)


if __name__ == "__main__":
    unittest.main()
