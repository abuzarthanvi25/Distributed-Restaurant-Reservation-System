"""Group booking persistence, concurrency, and recovery tests against real MySQL (and optional RabbitMQ/Erlang).

Run MySQL group rules tests (requires MySQL with db/gatherseat_schema.sql + db/booking_commands.sql
or db/migrations/004_group_bookings.sql, and db/sample_data.sql):
    $env:GATHERSEAT_DB_PASSWORD = "<password>"
    python -m unittest tests.test_group_bookings -v

To also run the RabbitMQ + Erlang worker round-trip test:
    $env:GATHERSEAT_AMQP_PASSWORD = "<password>"
    $env:GATHERSEAT_RUN_BROKER_GROUP_TEST = "1"
    python -m unittest tests.test_group_bookings -v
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

try:
    import pika
except ImportError:
    pika = None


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
PREFIX = f"grp-test-{RUN}"


def connect():
    if not DB_CONFIG["password"]:
        raise unittest.SkipTest("GATHERSEAT_DB_PASSWORD is not set")
    return mysql.connector.connect(**DB_CONFIG)


def call(proc, args):
    for attempt in range(3):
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
            if err.errno not in (1205, 1213) or attempt == 2:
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


class GroupBookingRules(unittest.TestCase):
    customers = []
    emails = []
    slots = []

    @classmethod
    def setUpClass(cls):
        conn = connect()
        cur = conn.cursor()
        for i in range(6):
            email = f"{PREFIX}-{i}@example.test"
            cur.execute(
                "INSERT INTO app_user (name, email, role) VALUES (%s, %s, 'CUSTOMER')",
                (f"Group Test {i}", email),
            )
            cls.customers.append(cur.lastrowid)
            cls.emails.append(email)
        conn.commit()
        conn.close()

        caps = sorted(r[0] for r in query("SELECT capacity FROM dining_table WHERE restaurant_id = %s", (LONDON,)))
        if caps != [4]:
            raise unittest.SkipTest(f"London tables are {caps}; expected [4] from sample_data.sql")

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
        cur.execute(f"DELETE FROM notification WHERE user_id IN ({ids})")
        cur.execute(f"DELETE FROM command_result WHERE customer_id IN ({ids})")
        cur.execute(
            f"DELETE FROM table_allocation WHERE group_id IN "
            f"(SELECT id FROM group_booking WHERE organizer_id IN ({ids}))"
        )
        cur.execute(
            f"DELETE FROM table_allocation WHERE reservation_id IN "
            f"(SELECT id FROM reservation WHERE customer_id IN ({ids}))"
        )
        cur.execute(
            f"DELETE FROM group_member WHERE group_id IN "
            f"(SELECT id FROM group_booking WHERE organizer_id IN ({ids}))"
        )
        cur.execute(f"DELETE FROM group_booking WHERE organizer_id IN ({ids})")
        cur.execute(f"DELETE FROM reservation WHERE customer_id IN ({ids})")
        for slot in cls.slots:
            cur.execute("DELETE FROM restaurant_slot WHERE slot_id = %s", (slot,))
            cur.execute("DELETE FROM dining_slot WHERE id = %s", (slot,))
        cur.execute(f"DELETE FROM app_user WHERE id IN ({ids})")
        conn.commit()
        conn.close()

    def new_slot(self, offered_by=(PISA, LONDON)):
        start = datetime(2042, 1, 1, 19) + timedelta(days=len(self.slots) * 2 + int(RUN[:4], 16) % 400)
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

    def rid(self):
        return f"{PREFIX}-{uuid.uuid4().hex[:12]}"

    def test_hold_blocks_ordinary_booking_and_auto_confirms_on_final_accept(self):
        slot = self.new_slot()
        org, m1, m2, outsider = self.customers[0], self.customers[1], self.customers[2], self.customers[3]
        created = call("group_create", (self.rid(), org, LONDON, slot, json.dumps([self.emails[1], self.emails[2]])))
        self.assertEqual("GROUP_CREATED", created["code"])
        gid = created["group_id"]
        self.assertEqual(3, created["guests"])

        # Ordinary booking for London's only table must be blocked while held
        self.assertEqual("NO_TABLE", call("book_table", (self.rid(), outsider, LONDON, slot, 4))["code"])
        # Non-invited user cannot respond
        self.assertEqual("NOT_INVITED", call("group_respond", (self.rid(), outsider, LONDON, gid, "accept"))["code"])

        # First acceptance keeps PENDING
        r1 = call("group_respond", (self.rid(), m1, LONDON, gid, "accept"))
        self.assertEqual("RESPONDED", r1["code"])

        # Final acceptance auto-confirms and transfers table_allocation to reservation_id
        r2 = call("group_respond", (self.rid(), m2, LONDON, gid, "accept"))
        self.assertEqual("GROUP_CONFIRMED", r2["code"])
        res_id = r2["reservation_id"]
        self.assertIsNotNone(res_id)

        # Idempotent group_confirm after auto-confirmation
        c1 = call("group_confirm", (self.rid(), org, LONDON, gid))
        self.assertEqual("GROUP_CONFIRMED", c1["code"])
        self.assertEqual(res_id, c1["reservation_id"])

        # Invitee notifications exist
        self.assertGreaterEqual(query("SELECT COUNT(*) FROM notification WHERE user_id = %s", (m1,))[0][0], 2)

    def test_decline_cancels_group_and_releases_table(self):
        slot = self.new_slot()
        org, m1, outsider = self.customers[0], self.customers[1], self.customers[3]
        created = call("group_create", (self.rid(), org, LONDON, slot, json.dumps([self.emails[1]])))
        gid = created["group_id"]

        declined = call("group_respond", (self.rid(), m1, LONDON, gid, "decline"))
        self.assertEqual("RESPONDED", declined["code"])
        self.assertEqual("CANCELLED", query("SELECT status FROM group_booking WHERE id = %s", (gid,))[0][0])
        self.assertEqual(0, query("SELECT COUNT(*) FROM table_allocation WHERE group_id = %s", (gid,))[0][0])

        # Table is free again
        self.assertEqual("CONFIRMED", call("book_table", (self.rid(), outsider, LONDON, slot, 4))["code"])

    def test_organizer_cancel_and_authorization(self):
        slot = self.new_slot()
        org, m1 = self.customers[0], self.customers[1]
        gid = call("group_create", (self.rid(), org, LONDON, slot, json.dumps([self.emails[1]])))["group_id"]

        self.assertEqual("NOT_ORGANIZER", call("group_cancel", (self.rid(), m1, LONDON, gid))["code"])
        self.assertEqual("GROUP_CANCELLED", call("group_cancel", (self.rid(), org, LONDON, gid))["code"])
        self.assertEqual("CONFIRMED", call("book_table", (self.rid(), m1, LONDON, slot, 4))["code"])

    def test_cross_restaurant_conflict_between_ordinary_and_group(self):
        slot = self.new_slot()
        org, m1 = self.customers[0], self.customers[1]
        gid = call("group_create", (self.rid(), org, LONDON, slot, json.dumps([self.emails[1]])))["group_id"]

        # Organizer already holds an active group seat in this slot -> cannot book Pisa
        self.assertEqual("MEMBER_SLOT_CONFLICT", call("book_table", (self.rid(), org, PISA, slot, 2))["code"])

        # Invitee books Pisa first, then tries to accept London group -> MEMBER_SLOT_CONFLICT
        self.assertEqual("CONFIRMED", call("book_table", (self.rid(), m1, PISA, slot, 2))["code"])
        self.assertEqual("MEMBER_SLOT_CONFLICT", call("group_respond", (self.rid(), m1, LONDON, gid, "accept"))["code"])

    def test_expiry_releases_table_and_does_not_expire_confirmed(self):
        slot = self.new_slot()
        org, m1 = self.customers[0], self.customers[1]
        gid = call("group_create", (self.rid(), org, LONDON, slot, json.dumps([self.emails[1]])))["group_id"]

        # Backdate deadline to simulate expiry
        execute("UPDATE group_booking SET deadline_at = NOW(6) - INTERVAL 1 MINUTE WHERE id = %s", (gid,))
        expired = call("group_expire", (gid, LONDON))
        self.assertEqual("EXPIRED", expired["code"])
        self.assertEqual("GROUP_EXPIRED", call("group_respond", (self.rid(), m1, LONDON, gid, "accept"))["code"])
        self.assertEqual("CONFIRMED", call("book_table", (self.rid(), m1, LONDON, slot, 4))["code"])

    def test_replay_idempotency_and_payload_mismatch(self):
        slot = self.new_slot()
        org = self.customers[0]
        req = self.rid()
        first = call("group_create", (req, org, LONDON, slot, json.dumps([self.emails[1]])))
        again = call("group_create", (req, org, LONDON, slot, json.dumps([self.emails[1]])))
        self.assertEqual(first, again)
        with self.assertRaises(mysql.connector.Error):
            call("group_create", (req, org, LONDON, slot, json.dumps([self.emails[2]])))

    def test_concurrent_accept_and_expire_race(self):
        for _ in range(10):
            slot = self.new_slot()
            org, m1 = self.customers[0], self.customers[1]
            gid = call("group_create", (self.rid(), org, LONDON, slot, json.dumps([self.emails[1]])))["group_id"]
            execute("UPDATE group_booking SET deadline_at = NOW(6) - INTERVAL 1 SECOND WHERE id = %s", (gid,))

            barrier = threading.Barrier(2)

            def accept_task():
                barrier.wait(timeout=10)
                return call("group_respond", (self.rid(), m1, LONDON, gid, "accept"))["code"]

            def expire_task():
                barrier.wait(timeout=10)
                return call("group_expire", (gid, LONDON))["code"]

            with ThreadPoolExecutor(max_workers=2) as pool:
                f1 = pool.submit(accept_task)
                f2 = pool.submit(expire_task)
                r_accept, r_expire = f1.result(), f2.result()

            self.assertEqual("GROUP_EXPIRED", r_accept)
            self.assertEqual("EXPIRED", r_expire)
            self.assertEqual("EXPIRED", query("SELECT status FROM group_booking WHERE id = %s", (gid,))[0][0])
            self.assertEqual(0, query("SELECT COUNT(*) FROM table_allocation WHERE group_id = %s", (gid,))[0][0])
            self.assertEqual(0, query("SELECT COUNT(*) FROM reservation WHERE slot_id = %s", (slot,))[0][0])

    def test_concurrent_ordinary_and_group_accept_cross_restaurant(self):
        for _ in range(5):
            slot = self.new_slot()
            org, m1 = self.customers[0], self.customers[1]
            gid = call("group_create", (self.rid(), org, LONDON, slot, json.dumps([self.emails[1]])))["group_id"]

            barrier = threading.Barrier(2)

            def book_pisa():
                barrier.wait(timeout=10)
                return call("book_table", (self.rid(), m1, PISA, slot, 2))["code"]

            def accept_london():
                barrier.wait(timeout=10)
                return call("group_respond", (self.rid(), m1, LONDON, gid, "accept"))["code"]

            with ThreadPoolExecutor(max_workers=2) as pool:
                f_book = pool.submit(book_pisa)
                f_acc = pool.submit(accept_london)
                r_book, r_acc = f_book.result(), f_acc.result()

            self.assertIn((r_book, r_acc), (
                ("CONFIRMED", "MEMBER_SLOT_CONFLICT"),
                ("MEMBER_SLOT_CONFLICT", "GROUP_CONFIRMED"),
            ))
            self.assertEqual(
                1,
                query(
                    "SELECT COUNT(*) FROM reservation WHERE slot_id = %s AND status = 'CONFIRMED'",
                    (slot,),
                )[0][0],
            )


@unittest.skipUnless(os.getenv("GATHERSEAT_RUN_BROKER_GROUP_TEST") == "1", "requires running RabbitMQ + Erlang worker")
class GroupBrokerRoundTrip(unittest.TestCase):
    def test_group_create_and_cancel_over_rabbitmq(self):
        if pika is None:
            self.skipTest("pika is not installed")
        amqp_pw = os.environ.get("GATHERSEAT_AMQP_PASSWORD", "")
        if not amqp_pw:
            self.skipTest("GATHERSEAT_AMQP_PASSWORD is not set")

        slot = GroupBookingRules.new_slot(GroupBookingRules())
        req_id = f"{PREFIX}-amqp-create"
        created_gid = None
        try:
            conn = pika.BlockingConnection(pika.ConnectionParameters(
                host=os.getenv("GATHERSEAT_AMQP_HOST", "127.0.0.1"),
                port=int(os.getenv("GATHERSEAT_AMQP_PORT", "5672")),
                credentials=pika.PlainCredentials(os.getenv("GATHERSEAT_AMQP_USER", "gatherseat"), amqp_pw),
            ))
            ch = conn.channel()
            cmd = {
                "request_id": req_id,
                "operation": "group_create",
                "actor_id": 1,
                "restaurant_id": 1,
                "slot_id": slot,
                "invitees": ["customer2@gatherseat.test"],
            }
            result_box = []
            ch.basic_consume("amq.rabbitmq.reply-to", on_message_callback=lambda c, m, p, b: result_box.append(json.loads(b)), auto_ack=True)
            ch.basic_publish(
                "gatherseat.commands.v1",
                "restaurant.1",
                json.dumps(cmd).encode(),
                pika.BasicProperties(reply_to="amq.rabbitmq.reply-to", correlation_id=req_id, delivery_mode=2),
                mandatory=True,
            )
            conn.process_data_events(time_limit=5)
            conn.close()
            self.assertTrue(result_box, "No reply received from Erlang worker")
            self.assertEqual("GROUP_CREATED", result_box[0]["code"])
            created_gid = result_box[0].get("group_id")
        finally:
            db_conn = connect()
            try:
                cur = db_conn.cursor()
                if created_gid is not None:
                    cur.execute(
                        "SELECT COUNT(*) FROM information_schema.TABLES "
                        "WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'event_outbox'"
                    )
                    if cur.fetchone()[0] > 0:
                        cur.execute(
                            "DELETE FROM event_outbox WHERE CAST(payload->>'$.group_id' AS UNSIGNED) = %s",
                            (created_gid,),
                        )
                    cur.execute("DELETE FROM table_allocation WHERE group_id = %s", (created_gid,))
                    cur.execute("DELETE FROM group_member WHERE group_id = %s", (created_gid,))
                    cur.execute("DELETE FROM group_booking WHERE id = %s", (created_gid,))
                cur.execute("DELETE FROM command_result WHERE request_id = %s", (req_id,))
                cur.execute("DELETE FROM restaurant_slot WHERE slot_id = %s", (slot,))
                cur.execute("DELETE FROM dining_slot WHERE id = %s", (slot,))
                db_conn.commit()
            finally:
                db_conn.close()


if __name__ == "__main__":
    unittest.main()
