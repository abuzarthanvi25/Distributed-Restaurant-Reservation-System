"""Live MySQL event capture tests. Apply migration 005 before running.
Run on the isolated sample-data stack with the Erlang publisher stopped so rows
remain available for inspection. No production data is used or deleted.
"""
import json
import uuid
import unittest
from datetime import datetime, timedelta

from tests.test_group_bookings import connect, call, query


class GroupEvents(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.prefix = 'events-' + uuid.uuid4().hex[:12]
        cls.users, cls.emails, cls.slots, cls.groups = [], [], [], []
        conn = connect()
        try:
            cur = conn.cursor()
            for i in range(3):
                email = f'{cls.prefix}-{i}@example.test'
                cur.execute("INSERT INTO app_user(name, email, role) VALUES (%s, %s, 'CUSTOMER')",
                            (cls.prefix, email))
                cls.users.append(cur.lastrowid)
                cls.emails.append(email)
            conn.commit()
        finally:
            conn.close()

    @classmethod
    def tearDownClass(cls):
        if not cls.users:
            return
        conn = connect()
        try:
            cur = conn.cursor()
            ids = ','.join(str(i) for i in cls.users)
            groups = ','.join(str(i) for i in cls.groups) or '0'
            cur.execute(f"DELETE FROM event_outbox WHERE CAST(payload->>'$.group_id' AS UNSIGNED) IN ({groups})")
            cur.execute(f'DELETE FROM notification WHERE user_id IN ({ids})')
            cur.execute(f'DELETE FROM command_result WHERE customer_id IN ({ids})')
            cur.execute(f'DELETE FROM table_allocation WHERE group_id IN ({groups}) OR reservation_id IN '
                        f'(SELECT id FROM reservation WHERE customer_id IN ({ids}))')
            cur.execute(f'DELETE FROM group_member WHERE group_id IN ({groups})')
            cur.execute(f'DELETE FROM group_booking WHERE id IN ({groups})')
            cur.execute(f'DELETE FROM reservation WHERE customer_id IN ({ids})')
            for slot in cls.slots:
                cur.execute('DELETE FROM restaurant_slot WHERE slot_id = %s', (slot,))
                cur.execute('DELETE FROM dining_slot WHERE id = %s', (slot,))
            cur.execute(f'DELETE FROM app_user WHERE id IN ({ids})')
            conn.commit()
        finally:
            conn.close()

    def create(self, members=1):
        conn = connect()
        try:
            cur = conn.cursor()
            start = datetime(2049, 1, 1, 19) + timedelta(days=len(self.slots))
            cur.execute('INSERT INTO dining_slot(starts_at, ends_at) VALUES (%s, %s)',
                        (start, start + timedelta(hours=2)))
            slot = cur.lastrowid
            self.slots.append(slot)
            cur.execute('INSERT INTO restaurant_slot VALUES (2, %s)', (slot,))
            conn.commit()
        finally:
            conn.close()
        request = self.rid()
        args = (request, self.users[0], 2, slot, json.dumps(self.emails[1:members + 1]))
        result = call('group_create', args)
        self.assertEqual('GROUP_CREATED', result['code'])
        group = result['group_id']
        self.groups.append(group)
        return group, args

    def rid(self):
        return self.prefix + '-' + uuid.uuid4().hex[:12]

    def events(self, group):
        rows = query("SELECT event_id, payload FROM event_outbox WHERE payload->>'$.group_id' = %s ORDER BY id",
                     (str(group),))
        return [(eid, json.loads(payload)) for eid, payload in rows]

    def test_creation_includes_all_recipients_and_replay_adds_no_event(self):
        group, args = self.create(2)
        events = self.events(group)
        self.assertEqual(1, len(events))
        event_id, event = events[0]
        self.assertEqual(event_id, event['event_id'])
        self.assertEqual(set(self.users), set(event['user_ids']))
        self.assertEqual('group_changed', event['type'])
        self.assertEqual('PENDING', event['status'])
        self.assertEqual('GROUP_CREATED', call('group_create', args)['code'])
        self.assertEqual(events, self.events(group))

    def test_responses_and_final_confirmation_have_events(self):
        group, _ = self.create(2)
        first = (self.rid(), self.users[1], 2, group, 'accept')
        self.assertEqual('RESPONDED', call('group_respond', first)['code'])
        self.assertEqual(2, len(self.events(group)))
        final = (self.rid(), self.users[2], 2, group, 'accept')
        result = call('group_respond', final)
        self.assertEqual('GROUP_CONFIRMED', result['code'])
        events = self.events(group)
        self.assertEqual('CONFIRMED', events[-1][1]['status'])
        self.assertEqual(result['reservation_id'], events[-1][1]['reservation_id'])
        self.assertEqual(result, call('group_respond', final))
        self.assertEqual(events, self.events(group))
        self.assertEqual('GROUP_CONFIRMED', call('group_confirm', (self.rid(), self.users[0], 2, group))['code'])
        self.assertEqual(events, self.events(group))

    def test_decline_and_organizer_cancel_capture_final_status(self):
        group, _ = self.create()
        call('group_respond', (self.rid(), self.users[1], 2, group, 'decline'))
        self.assertEqual('CANCELLED', self.events(group)[-1][1]['status'])
        other, _ = self.create()
        call('group_cancel', (self.rid(), self.users[0], 2, other))
        self.assertEqual('CANCELLED', self.events(other)[-1][1]['status'])

    def test_expiry_emits_once_and_releases_capacity(self):
        group, _ = self.create()
        conn = connect()
        try:
            cur = conn.cursor()
            cur.execute('UPDATE group_booking SET deadline_at = NOW(6) - INTERVAL 1 SECOND WHERE id = %s', (group,))
            conn.commit()
        finally:
            conn.close()
        self.assertEqual('EXPIRED', call('group_expire', (group, 2))['code'])
        events = self.events(group)
        self.assertEqual('EXPIRED', events[-1][1]['status'])
        self.assertEqual([], query('SELECT id FROM table_allocation WHERE group_id = %s', (group,)))
        call('group_expire', (group, 2))
        self.assertEqual(events, self.events(group))

    def test_rollback_hides_event_and_discards_it(self):
        group, _ = self.create()
        before = self.events(group)
        conn = connect()
        try:
            cur = conn.cursor()
            cur.execute("UPDATE group_member SET response='ACCEPTED' WHERE group_id=%s AND user_id=%s",
                        (group, self.users[1]))
            cur.execute("SELECT COUNT(*) FROM event_outbox WHERE payload->>'$.group_id' = %s", (str(group),))
            self.assertEqual(len(before) + 1, cur.fetchone()[0])
            self.assertEqual(before, self.events(group))
            conn.rollback()
        finally:
            conn.close()
        self.assertEqual(before, self.events(group))

    def test_cancellation_of_confirmed_reservation_emits(self):
        group, _ = self.create()
        result = call('group_respond', (self.rid(), self.users[1], 2, group, 'accept'))
        conn = connect()
        try:
            cur = conn.cursor()
            cur.callproc('cancel_booking', (result['reservation_id'], self.users[0]))
            for stored in cur.stored_results():
                stored.fetchall()
            conn.commit()
        finally:
            conn.close()
        self.assertEqual('CANCELLED', self.events(group)[-1][1]['status'])
