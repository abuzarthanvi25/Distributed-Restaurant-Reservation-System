-- Records baseline migrations on a fresh database initialization so controlled
-- migration tooling (db/migrate.py) never attempts to reapply 001-008.
INSERT IGNORE INTO schema_migrations (version, description) VALUES
('001_add_password_hash', 'Add password_hash column and seed user hashes'),
('002_booking_rules', 'Enforce member/slot uniqueness and smallest-table booking rules'),
('003_seed_slots', 'Seed 14-day future dining slots and Pisa tables'),
('004_group_bookings', 'Add group_booking, group_member, notification and group procedures'),
('005_group_outbox', 'Add event_outbox table, enqueue_group_changed procedure and group triggers'),
('006_waiting_lists', 'Add waitlist_entry, waitlist_offer, table_allocation.offer_id and waitlist procedures'),
('007_floor_plan', 'Add dining_area and the table floor-plan columns'),
('008_table_choice', 'Add book_table_at and group_create_at (optional chosen table)');
