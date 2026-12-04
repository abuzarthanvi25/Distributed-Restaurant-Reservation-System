-- Dev password for all seed users: GatherSeat#2026 (bcrypt, cost 12). Development only.
INSERT INTO app_user (id, name, email, password_hash, role) VALUES
(1, 'Customer One', 'customer1@gatherseat.test', '$2a$12$o3P1qRsneeGnUX/qi20H6.KiCG8HfvbA1YnZPOPMFCP7r1E1SAiUK', 'CUSTOMER'),
(2, 'Customer Two', 'customer2@gatherseat.test', '$2a$12$o3P1qRsneeGnUX/qi20H6.KiCG8HfvbA1YnZPOPMFCP7r1E1SAiUK', 'CUSTOMER'),
(3, 'Restaurant Manager', 'manager@gatherseat.test', '$2a$12$o3P1qRsneeGnUX/qi20H6.KiCG8HfvbA1YnZPOPMFCP7r1E1SAiUK', 'MANAGER'),
(4, 'Customer Three', 'customer3@gatherseat.test', '$2a$12$o3P1qRsneeGnUX/qi20H6.KiCG8HfvbA1YnZPOPMFCP7r1E1SAiUK', 'CUSTOMER');

INSERT INTO restaurant (id, name, city) VALUES
(1, 'GatherSeat Pisa', 'Pisa'),
(2, 'GatherSeat London', 'London');

INSERT INTO dining_table
(id, restaurant_id, table_number, capacity) VALUES
(1, 1, 1, 2),
(2, 1, 2, 4),
(3, 2, 1, 4);

INSERT INTO dining_slot (id, starts_at, ends_at) VALUES
(1, '2026-12-01 19:00:00', '2026-12-01 21:00:00'),
(2, '2026-12-01 21:00:00', '2026-12-01 23:00:00');

INSERT INTO restaurant_slot (restaurant_id, slot_id) VALUES
(1, 1),
(1, 2),
(2, 1);

-- Demo slots and tables (same as db/migrations/003_seed_slots.sql)
-- Dining slots for the next 14 days (lunch 12:00-14:00, dinner 19:00-21:00 and 21:00-23:00),
-- offered by every restaurant. Re-runnable: only missing slots and links are added.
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

INSERT INTO restaurant_slot (restaurant_id, slot_id)
SELECT r.id, s.id
FROM restaurant r
CROSS JOIN dining_slot s
WHERE s.starts_at >= CURDATE()
  AND NOT EXISTS (
      SELECT 1 FROM restaurant_slot rs
      WHERE rs.restaurant_id = r.id AND rs.slot_id = s.id
  );

-- Two more tables at GatherSeat Pisa (a 6-seater, and a second 2-seater whose id is higher than the 4-seater's,
-- so the "smallest table that fits" rule is visible). London keeps its single 4-seater.
INSERT INTO dining_table (restaurant_id, table_number, capacity)
SELECT x.restaurant_id, x.table_number, x.capacity
FROM (
    SELECT 1 AS restaurant_id, 3 AS table_number, 6 AS capacity
    UNION ALL SELECT 1, 4, 2
) x
WHERE EXISTS (SELECT 1 FROM restaurant r WHERE r.id = x.restaurant_id)
  AND NOT EXISTS (
      SELECT 1 FROM dining_table t
      WHERE t.restaurant_id = x.restaurant_id AND t.table_number = x.table_number
  );
