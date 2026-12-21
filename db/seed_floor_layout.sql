-- Demo floor plan: areas, table shapes and placements for the demo restaurants.
--
-- Repeatable and non-destructive. It only sets the display columns added by migration 007 (and adds areas), so
-- it never changes a booking, a capacity or a table number. Restaurants or tables that do not exist are skipped,
-- so it works on the default seed (restaurants 1 and 2) and on the demo catalogue (restaurants 1 to 6).
-- Positions are left empty on purpose: the web app lays tables out on a grid by itself.
--
-- Run (from the repository root), after db/migrations/007_floor_plan.sql:
--   docker compose exec -T mysql sh -c 'mysql -u gatherseat -p"$MYSQL_PASSWORD" gatherseat' < db/seed_floor_layout.sql

INSERT IGNORE INTO dining_area (restaurant_id, name, kind, sort_order)
SELECT x.restaurant_id, x.name, x.kind, x.sort_order
FROM (
    SELECT 1 AS restaurant_id, 'Main Hall' AS name, 'HALL' AS kind, 0 AS sort_order
    UNION ALL SELECT 1, 'Terrace', 'TERRACE', 1
    UNION ALL SELECT 2, 'Main Hall', 'HALL', 0
    UNION ALL SELECT 3, 'Main Hall', 'HALL', 0
    UNION ALL SELECT 3, 'Terrace', 'TERRACE', 1
    UNION ALL SELECT 3, 'Private Room', 'PRIVATE', 2
    UNION ALL SELECT 4, 'Main Hall', 'HALL', 0
    UNION ALL SELECT 4, 'Patio', 'PATIO', 1
    UNION ALL SELECT 5, 'Main Hall', 'HALL', 0
    UNION ALL SELECT 5, 'Bar', 'BAR', 1
    UNION ALL SELECT 6, 'Main Hall', 'HALL', 0
    UNION ALL SELECT 6, 'Terrace', 'TERRACE', 1
) x
WHERE EXISTS (SELECT 1 FROM restaurant r WHERE r.id = x.restaurant_id);

UPDATE dining_table t
JOIN (
    SELECT 1 AS restaurant_id, 1 AS table_number, 'Main Hall' AS area, 'ROUND' AS shape, 'WINDOW' AS placement
    UNION ALL SELECT 1, 2, 'Main Hall', 'SQUARE', 'STANDARD'
    UNION ALL SELECT 1, 3, 'Main Hall', 'RECTANGLE', 'BOOTH'
    UNION ALL SELECT 1, 4, 'Terrace', 'ROUND', 'OUTDOOR'
    UNION ALL SELECT 2, 1, 'Main Hall', 'SQUARE', 'WINDOW'
    UNION ALL SELECT 3, 1, 'Main Hall', 'ROUND', 'WINDOW'
    UNION ALL SELECT 3, 2, 'Main Hall', 'ROUND', 'STANDARD'
    UNION ALL SELECT 3, 3, 'Main Hall', 'SQUARE', 'STANDARD'
    UNION ALL SELECT 3, 4, 'Main Hall', 'SQUARE', 'BOOTH'
    UNION ALL SELECT 3, 5, 'Terrace', 'RECTANGLE', 'OUTDOOR'
    UNION ALL SELECT 3, 6, 'Private Room', 'RECTANGLE', 'PRIVATE'
    UNION ALL SELECT 4, 1, 'Main Hall', 'ROUND', 'WINDOW'
    UNION ALL SELECT 4, 2, 'Main Hall', 'SQUARE', 'STANDARD'
    UNION ALL SELECT 4, 3, 'Main Hall', 'SQUARE', 'BOOTH'
    UNION ALL SELECT 4, 4, 'Patio', 'RECTANGLE', 'OUTDOOR'
    UNION ALL SELECT 5, 1, 'Main Hall', 'ROUND', 'WINDOW'
    UNION ALL SELECT 5, 2, 'Bar', 'ROUND', 'BAR'
    UNION ALL SELECT 5, 3, 'Main Hall', 'SQUARE', 'STANDARD'
    UNION ALL SELECT 5, 4, 'Main Hall', 'SQUARE', 'BOOTH'
    UNION ALL SELECT 6, 1, 'Main Hall', 'SQUARE', 'WINDOW'
    UNION ALL SELECT 6, 2, 'Main Hall', 'SQUARE', 'STANDARD'
    UNION ALL SELECT 6, 3, 'Terrace', 'RECTANGLE', 'OUTDOOR'
    UNION ALL SELECT 6, 4, 'Terrace', 'RECTANGLE', 'OUTDOOR'
) x ON x.restaurant_id = t.restaurant_id AND x.table_number = t.table_number
JOIN dining_area a ON a.restaurant_id = x.restaurant_id AND a.name = x.area
SET t.area_id = a.id, t.shape = x.shape, t.placement = x.placement;
