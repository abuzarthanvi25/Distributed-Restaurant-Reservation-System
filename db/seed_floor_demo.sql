-- Demo floor plan with many tables, areas, shapes and placements. REMOVABLE: db/remove_floor_demo.sql undoes it.
--
-- What it does, for restaurants 1 (GatherSeat Pisa) and 2 (GatherSeat London) only:
--   * adds areas (main hall, terrace or patio, private room, bar),
--   * adds extra tables numbered 101 and up (a table number of 100 or more means "demo table"),
--   * lays out all of their tables, the original ones included (display columns only).
-- Capacities of the original tables are not changed. The demo tables DO change what the restaurants offer, for
-- example Pisa seats up to 10 and London up to 8, so tests/test_booking_rules.py (which expects the plain seed:
-- Pisa 2, 2, 4, 6 and London 4) will not pass while the demo is loaded. Run db/remove_floor_demo.sql first.
--
-- Repeatable and non-destructive. Needs db/migrations/007_floor_plan.sql. Run from the repository root:
--   docker compose exec -T mysql sh -c 'mysql -u gatherseat -p"$MYSQL_PASSWORD" gatherseat' < db/seed_floor_demo.sql

START TRANSACTION;

INSERT IGNORE INTO dining_area (restaurant_id, name, kind, sort_order)
SELECT x.restaurant_id, x.name, x.kind, x.sort_order
FROM (
    SELECT 1 AS restaurant_id, 'Main Hall' AS name, 'HALL' AS kind, 0 AS sort_order
    UNION ALL SELECT 1, 'Terrace', 'TERRACE', 1
    UNION ALL SELECT 1, 'Private Room', 'PRIVATE', 2
    UNION ALL SELECT 1, 'Bar', 'BAR', 3
    UNION ALL SELECT 2, 'Main Hall', 'HALL', 0
    UNION ALL SELECT 2, 'Patio', 'PATIO', 1
    UNION ALL SELECT 2, 'Bar', 'BAR', 2
) x
WHERE EXISTS (SELECT 1 FROM restaurant r WHERE r.id = x.restaurant_id);

-- Keep the sort order and kind of areas that already exist in line with the demo.
UPDATE dining_area a
JOIN (
    SELECT 1 AS restaurant_id, 'Main Hall' AS name, 'HALL' AS kind, 0 AS sort_order
    UNION ALL SELECT 1, 'Terrace', 'TERRACE', 1
    UNION ALL SELECT 1, 'Private Room', 'PRIVATE', 2
    UNION ALL SELECT 1, 'Bar', 'BAR', 3
    UNION ALL SELECT 2, 'Main Hall', 'HALL', 0
    UNION ALL SELECT 2, 'Patio', 'PATIO', 1
    UNION ALL SELECT 2, 'Bar', 'BAR', 2
) x ON x.restaurant_id = a.restaurant_id AND x.name = a.name
SET a.kind = x.kind, a.sort_order = x.sort_order;

-- The demo tables (numbers 101 and up). Existing table numbers are never touched.
INSERT INTO dining_table (restaurant_id, table_number, capacity)
SELECT x.restaurant_id, x.table_number, x.capacity
FROM (
    SELECT 1 AS restaurant_id, 1 AS table_number, 2 AS capacity, 'Main Hall' AS area, 'ROUND' AS shape, 'WINDOW' AS placement, 1 AS pos_col, 1 AS pos_row, 2 AS width, 2 AS height
    UNION ALL SELECT 1, 101, 2, 'Main Hall', 'ROUND', 'WINDOW', 4, 1, 2, 2
    UNION ALL SELECT 1, 102, 4, 'Main Hall', 'SQUARE', 'WINDOW', 7, 1, 3, 3
    UNION ALL SELECT 1, 103, 4, 'Main Hall', 'RECTANGLE', 'BOOTH', 13, 1, 4, 2
    UNION ALL SELECT 1, 104, 4, 'Main Hall', 'RECTANGLE', 'BOOTH', 13, 4, 4, 2
    UNION ALL SELECT 1, 3, 6, 'Main Hall', 'RECTANGLE', 'BOOTH', 13, 7, 5, 2
    UNION ALL SELECT 1, 2, 4, 'Main Hall', 'SQUARE', 'STANDARD', 1, 5, 3, 3
    UNION ALL SELECT 1, 105, 4, 'Main Hall', 'SQUARE', 'STANDARD', 5, 5, 3, 3
    UNION ALL SELECT 1, 106, 8, 'Main Hall', 'RECTANGLE', 'STANDARD', 1, 10, 6, 2
    UNION ALL SELECT 1, 4, 2, 'Terrace', 'ROUND', 'OUTDOOR', 1, 1, 2, 2
    UNION ALL SELECT 1, 107, 2, 'Terrace', 'ROUND', 'OUTDOOR', 4, 1, 2, 2
    UNION ALL SELECT 1, 108, 4, 'Terrace', 'SQUARE', 'OUTDOOR', 7, 1, 3, 3
    UNION ALL SELECT 1, 109, 4, 'Terrace', 'SQUARE', 'OUTDOOR', 11, 1, 3, 3
    UNION ALL SELECT 1, 110, 6, 'Terrace', 'RECTANGLE', 'OUTDOOR', 1, 5, 5, 2
    UNION ALL SELECT 1, 111, 6, 'Terrace', 'RECTANGLE', 'OUTDOOR', 8, 5, 5, 2
    UNION ALL SELECT 1, 112, 10, 'Private Room', 'RECTANGLE', 'PRIVATE', 2, 2, 7, 2
    UNION ALL SELECT 1, 113, 6, 'Private Room', 'RECTANGLE', 'PRIVATE', 2, 6, 5, 2
    UNION ALL SELECT 1, 114, 2, 'Bar', 'ROUND', 'BAR', 1, 1, 2, 2
    UNION ALL SELECT 1, 115, 2, 'Bar', 'ROUND', 'BAR', 4, 1, 2, 2
    UNION ALL SELECT 1, 116, 2, 'Bar', 'ROUND', 'BAR', 7, 1, 2, 2
    UNION ALL SELECT 1, 117, 2, 'Bar', 'ROUND', 'BAR', 10, 1, 2, 2
    UNION ALL SELECT 2, 1, 4, 'Main Hall', 'SQUARE', 'WINDOW', 1, 1, 3, 3
    UNION ALL SELECT 2, 101, 2, 'Main Hall', 'ROUND', 'WINDOW', 5, 1, 2, 2
    UNION ALL SELECT 2, 102, 2, 'Main Hall', 'ROUND', 'WINDOW', 8, 1, 2, 2
    UNION ALL SELECT 2, 103, 6, 'Main Hall', 'RECTANGLE', 'BOOTH', 11, 1, 5, 2
    UNION ALL SELECT 2, 104, 4, 'Main Hall', 'SQUARE', 'STANDARD', 1, 5, 3, 3
    UNION ALL SELECT 2, 105, 4, 'Main Hall', 'SQUARE', 'STANDARD', 5, 5, 3, 3
    UNION ALL SELECT 2, 106, 8, 'Main Hall', 'RECTANGLE', 'STANDARD', 9, 5, 6, 2
    UNION ALL SELECT 2, 107, 2, 'Patio', 'ROUND', 'OUTDOOR', 1, 1, 2, 2
    UNION ALL SELECT 2, 108, 2, 'Patio', 'ROUND', 'OUTDOOR', 4, 1, 2, 2
    UNION ALL SELECT 2, 109, 4, 'Patio', 'SQUARE', 'OUTDOOR', 7, 1, 3, 3
    UNION ALL SELECT 2, 110, 4, 'Patio', 'SQUARE', 'OUTDOOR', 11, 1, 3, 3
    UNION ALL SELECT 2, 111, 6, 'Patio', 'RECTANGLE', 'OUTDOOR', 2, 5, 5, 2
    UNION ALL SELECT 2, 112, 2, 'Bar', 'ROUND', 'BAR', 1, 1, 2, 2
    UNION ALL SELECT 2, 113, 2, 'Bar', 'ROUND', 'BAR', 4, 1, 2, 2
    UNION ALL SELECT 2, 114, 2, 'Bar', 'ROUND', 'BAR', 7, 1, 2, 2
) x
WHERE x.table_number >= 100
  AND EXISTS (SELECT 1 FROM restaurant r WHERE r.id = x.restaurant_id)
  AND NOT EXISTS (
      SELECT 1 FROM dining_table t
      WHERE t.restaurant_id = x.restaurant_id AND t.table_number = x.table_number
  );

-- Area, shape, placement and position of every table in the list (original and demo).
UPDATE dining_table t
JOIN (
    SELECT 1 AS restaurant_id, 1 AS table_number, 2 AS capacity, 'Main Hall' AS area, 'ROUND' AS shape, 'WINDOW' AS placement, 1 AS pos_col, 1 AS pos_row, 2 AS width, 2 AS height
    UNION ALL SELECT 1, 101, 2, 'Main Hall', 'ROUND', 'WINDOW', 4, 1, 2, 2
    UNION ALL SELECT 1, 102, 4, 'Main Hall', 'SQUARE', 'WINDOW', 7, 1, 3, 3
    UNION ALL SELECT 1, 103, 4, 'Main Hall', 'RECTANGLE', 'BOOTH', 13, 1, 4, 2
    UNION ALL SELECT 1, 104, 4, 'Main Hall', 'RECTANGLE', 'BOOTH', 13, 4, 4, 2
    UNION ALL SELECT 1, 3, 6, 'Main Hall', 'RECTANGLE', 'BOOTH', 13, 7, 5, 2
    UNION ALL SELECT 1, 2, 4, 'Main Hall', 'SQUARE', 'STANDARD', 1, 5, 3, 3
    UNION ALL SELECT 1, 105, 4, 'Main Hall', 'SQUARE', 'STANDARD', 5, 5, 3, 3
    UNION ALL SELECT 1, 106, 8, 'Main Hall', 'RECTANGLE', 'STANDARD', 1, 10, 6, 2
    UNION ALL SELECT 1, 4, 2, 'Terrace', 'ROUND', 'OUTDOOR', 1, 1, 2, 2
    UNION ALL SELECT 1, 107, 2, 'Terrace', 'ROUND', 'OUTDOOR', 4, 1, 2, 2
    UNION ALL SELECT 1, 108, 4, 'Terrace', 'SQUARE', 'OUTDOOR', 7, 1, 3, 3
    UNION ALL SELECT 1, 109, 4, 'Terrace', 'SQUARE', 'OUTDOOR', 11, 1, 3, 3
    UNION ALL SELECT 1, 110, 6, 'Terrace', 'RECTANGLE', 'OUTDOOR', 1, 5, 5, 2
    UNION ALL SELECT 1, 111, 6, 'Terrace', 'RECTANGLE', 'OUTDOOR', 8, 5, 5, 2
    UNION ALL SELECT 1, 112, 10, 'Private Room', 'RECTANGLE', 'PRIVATE', 2, 2, 7, 2
    UNION ALL SELECT 1, 113, 6, 'Private Room', 'RECTANGLE', 'PRIVATE', 2, 6, 5, 2
    UNION ALL SELECT 1, 114, 2, 'Bar', 'ROUND', 'BAR', 1, 1, 2, 2
    UNION ALL SELECT 1, 115, 2, 'Bar', 'ROUND', 'BAR', 4, 1, 2, 2
    UNION ALL SELECT 1, 116, 2, 'Bar', 'ROUND', 'BAR', 7, 1, 2, 2
    UNION ALL SELECT 1, 117, 2, 'Bar', 'ROUND', 'BAR', 10, 1, 2, 2
    UNION ALL SELECT 2, 1, 4, 'Main Hall', 'SQUARE', 'WINDOW', 1, 1, 3, 3
    UNION ALL SELECT 2, 101, 2, 'Main Hall', 'ROUND', 'WINDOW', 5, 1, 2, 2
    UNION ALL SELECT 2, 102, 2, 'Main Hall', 'ROUND', 'WINDOW', 8, 1, 2, 2
    UNION ALL SELECT 2, 103, 6, 'Main Hall', 'RECTANGLE', 'BOOTH', 11, 1, 5, 2
    UNION ALL SELECT 2, 104, 4, 'Main Hall', 'SQUARE', 'STANDARD', 1, 5, 3, 3
    UNION ALL SELECT 2, 105, 4, 'Main Hall', 'SQUARE', 'STANDARD', 5, 5, 3, 3
    UNION ALL SELECT 2, 106, 8, 'Main Hall', 'RECTANGLE', 'STANDARD', 9, 5, 6, 2
    UNION ALL SELECT 2, 107, 2, 'Patio', 'ROUND', 'OUTDOOR', 1, 1, 2, 2
    UNION ALL SELECT 2, 108, 2, 'Patio', 'ROUND', 'OUTDOOR', 4, 1, 2, 2
    UNION ALL SELECT 2, 109, 4, 'Patio', 'SQUARE', 'OUTDOOR', 7, 1, 3, 3
    UNION ALL SELECT 2, 110, 4, 'Patio', 'SQUARE', 'OUTDOOR', 11, 1, 3, 3
    UNION ALL SELECT 2, 111, 6, 'Patio', 'RECTANGLE', 'OUTDOOR', 2, 5, 5, 2
    UNION ALL SELECT 2, 112, 2, 'Bar', 'ROUND', 'BAR', 1, 1, 2, 2
    UNION ALL SELECT 2, 113, 2, 'Bar', 'ROUND', 'BAR', 4, 1, 2, 2
    UNION ALL SELECT 2, 114, 2, 'Bar', 'ROUND', 'BAR', 7, 1, 2, 2
) x ON x.restaurant_id = t.restaurant_id AND x.table_number = t.table_number
JOIN dining_area a ON a.restaurant_id = x.restaurant_id AND a.name = x.area
SET t.area_id = a.id, t.shape = x.shape, t.placement = x.placement,
    t.pos_col = x.pos_col, t.pos_row = x.pos_row, t.width = x.width, t.height = x.height;

COMMIT;
