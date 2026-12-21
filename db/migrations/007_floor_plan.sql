-- 007: dining areas and table attributes (floor plan).
--
-- Purely additive. Nothing that books, cancels or allocates a table reads these columns, so booking behaviour is
-- unchanged. They only describe the room, so the customer pages can draw it:
--   * dining_area: the named parts of a restaurant (main hall, patio, terrace, private room, bar).
--   * dining_table.area_id / shape / placement: where a table is and what it is like.
--   * dining_table.pos_col / pos_row / width / height: where to draw it on the floor plan, in grid cells.
--     width = 0 means "not laid out yet": the web app arranges such tables on a grid by itself.
--
-- Re-runnable: every step checks first. Existing tables are placed in a "Main Hall" of their restaurant.
-- Needs MySQL root or a user with ALTER and CREATE ROUTINE (same as migrations 004 to 006).

DELIMITER $$

DROP PROCEDURE IF EXISTS _mig007_add_column$$
CREATE PROCEDURE _mig007_add_column(IN p_column VARCHAR(64), IN p_definition VARCHAR(255))
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM information_schema.COLUMNS
        WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'dining_table' AND COLUMN_NAME = p_column
    ) THEN
        SET @mig007_sql = CONCAT('ALTER TABLE dining_table ADD COLUMN ', p_column, ' ', p_definition);
        PREPARE mig007_stmt FROM @mig007_sql;
        EXECUTE mig007_stmt;
        DEALLOCATE PREPARE mig007_stmt;
    END IF;
END$$

DELIMITER ;

CREATE TABLE IF NOT EXISTS dining_area (
    id BIGINT PRIMARY KEY AUTO_INCREMENT,
    restaurant_id BIGINT NOT NULL,
    name VARCHAR(60) NOT NULL,
    kind ENUM('HALL', 'PATIO', 'TERRACE', 'PRIVATE', 'BAR') NOT NULL DEFAULT 'HALL',
    sort_order INT NOT NULL DEFAULT 0,
    FOREIGN KEY (restaurant_id) REFERENCES restaurant(id),
    UNIQUE KEY uq_area_name (restaurant_id, name)
) ENGINE=InnoDB;

CALL _mig007_add_column('area_id', 'BIGINT NULL');
CALL _mig007_add_column('shape', "ENUM('ROUND', 'SQUARE', 'RECTANGLE') NULL");
CALL _mig007_add_column('placement', "ENUM('STANDARD', 'WINDOW', 'BOOTH', 'BAR', 'OUTDOOR', 'PRIVATE') NOT NULL DEFAULT 'STANDARD'");
CALL _mig007_add_column('pos_col', 'SMALLINT UNSIGNED NOT NULL DEFAULT 0');
CALL _mig007_add_column('pos_row', 'SMALLINT UNSIGNED NOT NULL DEFAULT 0');
CALL _mig007_add_column('width', 'SMALLINT UNSIGNED NOT NULL DEFAULT 0');
CALL _mig007_add_column('height', 'SMALLINT UNSIGNED NOT NULL DEFAULT 0');

DROP PROCEDURE IF EXISTS _mig007_add_column;

DROP PROCEDURE IF EXISTS _mig007_add_area_fk;
DELIMITER $$
CREATE PROCEDURE _mig007_add_area_fk()
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM information_schema.TABLE_CONSTRAINTS
        WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'dining_table'
          AND CONSTRAINT_NAME = 'fk_table_area' AND CONSTRAINT_TYPE = 'FOREIGN KEY'
    ) THEN
        ALTER TABLE dining_table
            ADD CONSTRAINT fk_table_area FOREIGN KEY (area_id) REFERENCES dining_area(id);
    END IF;
END$$
DELIMITER ;
CALL _mig007_add_area_fk();
DROP PROCEDURE IF EXISTS _mig007_add_area_fk;

-- Every restaurant that has no area yet gets a main hall, and tables without an area go there.
INSERT INTO dining_area (restaurant_id, name, kind, sort_order)
SELECT r.id, 'Main Hall', 'HALL', 0
FROM restaurant r
WHERE NOT EXISTS (SELECT 1 FROM dining_area a WHERE a.restaurant_id = r.id);

UPDATE dining_table t
JOIN dining_area a ON a.restaurant_id = t.restaurant_id
    AND a.id = (SELECT MIN(a2.id) FROM dining_area a2 WHERE a2.restaurant_id = t.restaurant_id)
SET t.area_id = a.id
WHERE t.area_id IS NULL;
