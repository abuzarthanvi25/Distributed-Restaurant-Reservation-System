-- Demo catalogue for a running database: six dummy restaurants, their tables and two weeks of dining slots.
--
-- DESTRUCTIVE. It deletes every booking (reservation, table_allocation, command_result) and the whole
-- restaurant catalogue (restaurant, dining_table, dining_slot, restaurant_slot), then rebuilds it.
-- Users (app_user) are kept. Re-runnable.
--
-- Restaurant ids are fixed at 1-6 because the Erlang worker only serves the ids listed in
-- GATHERSEAT_RESTAURANT_IDS (compose.yaml sets 1,2,3,4,5,6).
--
-- This is NOT part of the docker-entrypoint seed: db/sample_data.sql stays as it is because the tests in
-- tests/ and src/erlang/test expect restaurants 1 and 2 of that file.
--
-- Run (from the repository root):
--   docker compose exec -T mysql sh -c 'mysql -ugatherseat -p"$MYSQL_PASSWORD" gatherseat' < db/seed_demo_restaurants.sql

START TRANSACTION;

-- 1. Bookings: children first.
DELETE FROM command_result;
DELETE FROM table_allocation;
DELETE FROM reservation;

-- 2. Catalogue: nothing references these rows any more.
DELETE FROM restaurant_slot;
DELETE FROM dining_table;
DELETE FROM restaurant;
DELETE FROM dining_slot;

-- 3. Restaurants (dummy names).
INSERT INTO restaurant (id, name, city) VALUES
(1, 'Trattoria del Borgo', 'Pisa'),
(2, 'Osteria Lumi',        'Florence'),
(3, 'Ristorante Alba',     'Rome'),
(4, 'Locanda Verde',       'Milan'),
(5, 'Maison Bleue',        'Paris'),
(6, 'Casa Ribera',         'Barcelona');

-- 4. Tables with mixed capacities, so "smallest table that fits" and "too many guests" both show up.
INSERT INTO dining_table (restaurant_id, table_number, capacity) VALUES
(1, 1, 2), (1, 2, 2), (1, 3, 4), (1, 4, 4), (1, 5, 6),
(2, 1, 2), (2, 2, 4), (2, 3, 4), (2, 4, 6),
(3, 1, 2), (3, 2, 2), (3, 3, 4), (3, 4, 4), (3, 5, 6), (3, 6, 8),
(4, 1, 2), (4, 2, 4), (4, 3, 4), (4, 4, 6),
(5, 1, 2), (5, 2, 2), (5, 3, 4), (5, 4, 4),
(6, 1, 4), (6, 2, 4), (6, 3, 6), (6, 4, 8);

-- 5. Dining slots for today and the next 13 days (lunch 12-14, dinner 19-21 and 21-23), offered by every
--    restaurant. Same statements as db/migrations/003_seed_slots.sql.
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
) t;

INSERT INTO restaurant_slot (restaurant_id, slot_id)
SELECT r.id, s.id
FROM restaurant r
CROSS JOIN dining_slot s;

COMMIT;

-- DDL commits implicitly, so it runs after the transaction. New restaurants must not collide with ids 1-6.
ALTER TABLE restaurant AUTO_INCREMENT = 7;
