-- Non-destructive, repeatable demo catalogue for a running GatherSeat database.
--
-- SAFE AND REPEATABLE:
--   * Never deletes existing users, bookings, group holds, notifications or outbox events.
--   * Preserves restaurants 1 (GatherSeat Pisa, tables 2/4/6/2) and 2 (GatherSeat London, table 4)
--     so tests/test_booking_rules.py and tests/test_group_bookings.py remain compatible.
--   * Adds demo restaurants 3-6 (matching GATHERSEAT_RESTAURANT_IDS=1,2,3,4,5,6 in compose.yaml),
--     mixed-capacity tables, extra demo customers, and 14 days of future dining slots.
--
-- Run (from the repository root):
--   docker compose exec -T mysql sh -c 'mysql -u gatherseat -p"$MYSQL_PASSWORD" gatherseat' < db/seed_demo_restaurants.sql

START TRANSACTION;

-- 1. Demo users (development password: GatherSeat#2026, bcrypt cost 12). Existing users are preserved.
INSERT IGNORE INTO app_user (id, name, email, password_hash, role) VALUES
(1, 'Customer One',       'customer1@gatherseat.test', '$2a$12$o3P1qRsneeGnUX/qi20H6.KiCG8HfvbA1YnZPOPMFCP7r1E1SAiUK', 'CUSTOMER'),
(2, 'Customer Two',       'customer2@gatherseat.test', '$2a$12$o3P1qRsneeGnUX/qi20H6.KiCG8HfvbA1YnZPOPMFCP7r1E1SAiUK', 'CUSTOMER'),
(3, 'Restaurant Manager', 'manager@gatherseat.test',   '$2a$12$o3P1qRsneeGnUX/qi20H6.KiCG8HfvbA1YnZPOPMFCP7r1E1SAiUK', 'MANAGER'),
(4, 'Customer Three',     'customer3@gatherseat.test', '$2a$12$o3P1qRsneeGnUX/qi20H6.KiCG8HfvbA1YnZPOPMFCP7r1E1SAiUK', 'CUSTOMER'),
(5, 'Customer Four',      'customer4@gatherseat.test', '$2a$12$o3P1qRsneeGnUX/qi20H6.KiCG8HfvbA1YnZPOPMFCP7r1E1SAiUK', 'CUSTOMER');

-- 2. Restaurants 1-6 (preserves existing restaurants 1 and 2 if already seeded).
INSERT IGNORE INTO restaurant (id, name, city) VALUES
(1, 'GatherSeat Pisa',   'Pisa'),
(2, 'GatherSeat London', 'London'),
(3, 'Ristorante Alba',   'Rome'),
(4, 'Locanda Verde',     'Milan'),
(5, 'Maison Bleue',      'Paris'),
(6, 'Casa Ribera',       'Barcelona');

-- 3. Tables with mixed capacities (inserts only missing (restaurant_id, table_number) pairs).
--    Restaurants 1 and 2 retain their exact test-compatible table layouts.
INSERT INTO dining_table (restaurant_id, table_number, capacity)
SELECT x.restaurant_id, x.table_number, x.capacity
FROM (
    SELECT 1 AS restaurant_id, 1 AS table_number, 2 AS capacity
    UNION ALL SELECT 1, 2, 4
    UNION ALL SELECT 1, 3, 6
    UNION ALL SELECT 1, 4, 2
    UNION ALL SELECT 2, 1, 4
    UNION ALL SELECT 3, 1, 2
    UNION ALL SELECT 3, 2, 2
    UNION ALL SELECT 3, 3, 4
    UNION ALL SELECT 3, 4, 4
    UNION ALL SELECT 3, 5, 6
    UNION ALL SELECT 3, 6, 8
    UNION ALL SELECT 4, 1, 2
    UNION ALL SELECT 4, 2, 4
    UNION ALL SELECT 4, 3, 4
    UNION ALL SELECT 4, 4, 6
    UNION ALL SELECT 5, 1, 2
    UNION ALL SELECT 5, 2, 2
    UNION ALL SELECT 5, 3, 4
    UNION ALL SELECT 5, 4, 4
    UNION ALL SELECT 6, 1, 4
    UNION ALL SELECT 6, 2, 4
    UNION ALL SELECT 6, 3, 6
    UNION ALL SELECT 6, 4, 8
) x
WHERE EXISTS (SELECT 1 FROM restaurant r WHERE r.id = x.restaurant_id)
  AND NOT EXISTS (
      SELECT 1 FROM dining_table t
      WHERE t.restaurant_id = x.restaurant_id AND t.table_number = x.table_number
  );

-- 4. Future dining slots for today and the next 13 days (12:00-14:00, 19:00-21:00, 21:00-23:00).
INSERT INTO dining_slot (starts_at, ends_at)
SELECT d.day + INTERVAL t.start_hour HOUR, d.day + INTERVAL t.end_hour HOUR
FROM (
    WITH RECURSIVE days(n) AS (
        SELECT 0 UNION ALL SELECT n + 1 FROM days WHERE n < 13
    )
    SELECT CURDATE() + INTERVAL n DAY AS day FROM days
) d
CROSS JOIN (
    SELECT 12 AS start_hour, 14 AS end_hour
    UNION ALL SELECT 19, 21
    UNION ALL SELECT 21, 23
) t
WHERE NOT EXISTS (
    SELECT 1 FROM dining_slot s WHERE s.starts_at = d.day + INTERVAL t.start_hour HOUR
);

-- 5. Offer every future slot at all restaurants 1-6 (ignores existing links).
INSERT IGNORE INTO restaurant_slot (restaurant_id, slot_id)
SELECT r.id, s.id
FROM restaurant r
CROSS JOIN dining_slot s
WHERE s.starts_at >= CURDATE();

COMMIT;

-- DDL commits implicitly; ensures future manager-created restaurants do not collide with ids 1-6.
ALTER TABLE restaurant AUTO_INCREMENT = 7;
