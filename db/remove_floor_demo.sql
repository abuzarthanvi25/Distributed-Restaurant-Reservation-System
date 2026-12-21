-- Removes db/seed_floor_demo.sql and puts restaurants 1 and 2 back to the plain data from sample_data.sql.
--
--   * Deletes the demo tables (table number 100 or more) of restaurants 1 and 2, but only tables that no
--     booking, group hold, waiting-list offer or allocation has ever pointed at. A demo table somebody booked is
--     kept, so history stays intact; the last query lists such tables. Cancel or delete those bookings first
--     if you want them gone.
--   * Resets the display columns of the remaining tables (shape, placement, position) and puts them back in
--     the restaurant's first area.
--   * Deletes the other areas of restaurants 1 and 2 once they hold no tables.
--
-- Repeatable. Run from the repository root:
--   docker compose exec -T mysql sh -c 'mysql -u gatherseat -p"$MYSQL_PASSWORD" gatherseat' < db/remove_floor_demo.sql

START TRANSACTION;

DELETE t FROM dining_table t
WHERE t.restaurant_id IN (1, 2)
  AND t.table_number >= 100
  AND NOT EXISTS (SELECT 1 FROM reservation r WHERE r.table_id = t.id)
  AND NOT EXISTS (SELECT 1 FROM group_booking g WHERE g.table_id = t.id)
  AND NOT EXISTS (SELECT 1 FROM waitlist_offer o WHERE o.table_id = t.id)
  AND NOT EXISTS (SELECT 1 FROM table_allocation a WHERE a.table_id = t.id);

UPDATE dining_table t
JOIN dining_area first_area ON first_area.restaurant_id = t.restaurant_id
    AND first_area.id = (SELECT MIN(a.id) FROM dining_area a WHERE a.restaurant_id = t.restaurant_id)
SET t.area_id = first_area.id, t.shape = NULL, t.placement = 'STANDARD',
    t.pos_col = 0, t.pos_row = 0, t.width = 0, t.height = 0
WHERE t.restaurant_id IN (1, 2) AND t.table_number < 100;

DELETE a FROM dining_area a
WHERE a.restaurant_id IN (1, 2)
  AND a.id <> (SELECT m.id FROM (SELECT MIN(id) AS id, restaurant_id FROM dining_area GROUP BY restaurant_id) m
               WHERE m.restaurant_id = a.restaurant_id)
  AND NOT EXISTS (SELECT 1 FROM dining_table t WHERE t.area_id = a.id);

COMMIT;

-- Demo tables that could not be removed because they have bookings (empty when everything is gone):
SELECT t.restaurant_id, t.table_number, t.capacity
FROM dining_table t
WHERE t.restaurant_id IN (1, 2) AND t.table_number >= 100;
