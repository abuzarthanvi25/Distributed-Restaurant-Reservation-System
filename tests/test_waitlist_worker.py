"""Opt-in broker -> Erlang -> MySQL waiting-list check on an isolated seeded stack.

Set GATHERSEAT_RUN_WAITLIST_WORKER_TEST=1 and normal DB/AMQP environment variables,
start a real worker serving restaurant 2, then run:
    python -m unittest tests.test_waitlist_worker -v
Do not run against shared/demo data. Reuses isolated fixture creation and cleanup.
"""
import json
import os
import time
import unittest
import uuid

import pika
from tests import test_waitlist_bookings as fixtures


@unittest.skipUnless(os.getenv('GATHERSEAT_RUN_WAITLIST_WORKER_TEST') == '1',
                     'requires an isolated live worker and broker')
class WaitlistWorkerTest(unittest.TestCase):
    customers, emails, slots = [], [], []
    make_slot = fixtures.WaitlistBookingTests.make_slot
    req = fixtures.WaitlistBookingTests.req

    @classmethod
    def setUpClass(cls):
        # Check sample topology before creating test users.
        if fixtures.query('SELECT capacity FROM dining_table WHERE restaurant_id=2') != [(4,)]:
            raise unittest.SkipTest('requires sample London restaurant with one four-seat table')
        if sorted(row[0] for row in fixtures.query('SELECT capacity FROM dining_table WHERE restaurant_id=1')) != [2, 2, 4, 6]:
            raise unittest.SkipTest('requires sample Pisa tables')
        cls.addClassCleanup(fixtures.WaitlistBookingTests.tearDownClass.__func__, cls)
        fixtures.WaitlistBookingTests.setUpClass.__func__(cls)

    def setUp(self):
        password = os.getenv('GATHERSEAT_AMQP_PASSWORD')
        if not password:
            self.skipTest('GATHERSEAT_AMQP_PASSWORD is not set')
        self.connection = pika.BlockingConnection(pika.ConnectionParameters(
            host=os.getenv('GATHERSEAT_AMQP_HOST', '127.0.0.1'),
            port=int(os.getenv('GATHERSEAT_AMQP_PORT', '5672')),
            virtual_host=os.getenv('GATHERSEAT_AMQP_VHOST', '/'),
            credentials=pika.PlainCredentials(os.getenv('GATHERSEAT_AMQP_USER', 'gatherseat'), password),
            socket_timeout=5, blocked_connection_timeout=10))
        self.addCleanup(self.connection.close)
        self.channel = self.connection.channel()
        self.channel.confirm_delivery()
        self.queue = self.channel.queue_declare(queue='', exclusive=True, auto_delete=True).method.queue

    def command(self, operation, actor, **fields):
        return {'request_id': 'wl-amqp-' + uuid.uuid4().hex, 'operation': operation,
                'actor_id': actor, 'restaurant_id': 2, **fields}

    def rpc(self, command):
        request = command['request_id']
        correlation = uuid.uuid4().hex
        self.channel.basic_publish(exchange='gatherseat.commands.v1', routing_key='restaurant.2',
            body=json.dumps(command).encode(), mandatory=True,
            properties=pika.BasicProperties(reply_to=self.queue, correlation_id=correlation,
                                            content_type='application/json', delivery_mode=2))
        deadline = time.monotonic() + 20
        while time.monotonic() < deadline:
            method, props, body = self.channel.basic_get(self.queue, auto_ack=True)
            if method and props.correlation_id == correlation:
                result = json.loads(body)
                self.assertEqual(request, result['request_id'])
                return result
            self.connection.sleep(0.05)
        self.fail(f'No reply for {command["operation"]}; outcome unknown')

    def test_fifo_expiry_and_replay_through_worker(self):
        slot = self.make_slot()
        a, b, c = self.customers[:3]
        book = self.rpc(self.command('book', a, slot_id=slot, guests=4))
        self.assertEqual('CONFIRMED', book['code'])
        first = self.command('waitlist_join', b, slot_id=slot, guests=2)
        joined = self.rpc(first)
        self.assertEqual('WAITLIST_JOINED', joined['code'])
        self.assertEqual(joined, self.rpc(first))
        second = self.rpc(self.command('waitlist_join', c, slot_id=slot, guests=2))
        self.assertEqual('WAITLIST_JOINED', second['code'])
        cancel = self.rpc(self.command('cancel', a, reservation_id=book['reservation_id']))
        self.assertEqual('CANCELLED', cancel['code'])
        [(offer,)] = fixtures.query('SELECT id FROM waitlist_offer WHERE entry_id=%s', (joined['entry_id'],))
        fixtures.execute('UPDATE waitlist_offer SET deadline_at=NOW(6)-INTERVAL 1 SECOND WHERE id=%s', (offer,))
        deadline = time.monotonic() + 30
        promoted = []
        while time.monotonic() < deadline:
            promoted = fixtures.query("SELECT id FROM waitlist_offer WHERE entry_id=%s AND status='OFFERED'", (second['entry_id'],))
            if promoted:
                break
            self.connection.sleep(0.2)
        self.assertEqual(1, len(promoted), 'sweeper did not promote the second entry')
        self.assertEqual([('EXPIRED',)], fixtures.query('SELECT status FROM waitlist_offer WHERE id=%s', (offer,)))
        accept = self.command('waitlist_respond', c, offer_id=promoted[0][0], response='accept')
        result = self.rpc(accept)
        self.assertEqual('OFFER_ACCEPTED', result['code'])
        self.assertEqual(result, self.rpc(accept))
        self.assertEqual([(result['reservation_id'],)], fixtures.query(
            'SELECT reservation_id FROM table_allocation WHERE slot_id=%s AND table_id=%s', (slot, result['table_id'])))
