-- Migration 006: Waiting-list persistence, exclusive table offers, and unified lock-order procedures.
--
-- Target: Upgrade an existing GatherSeat MySQL 8.4 database from migration 005 to 006
-- without modifying or deleting any existing reservation, group_booking, or table_allocation rows.
--
-- Requirements:
--   * Execute as MySQL `root` (or a user with ALTER, CREATE, CREATE ROUTINE, DROP, REFERENCES).
--   * Migrations 004 and 005 must already be applied (enforced before any DDL runs).
--   * Preferred invocation: `python db/migrate.py --apply`
--
-- MySQL DDL Implicit-Commit Caveat & Recovery:
--   MySQL 8.4 implicitly commits every CREATE TABLE / ALTER TABLE / DROP PROCEDURE statement.
--   If execution is interrupted partway through this file, the database may end up in a PARTIAL
--   006 state (for example, `waitlist_entry` created without the 3-way CHECK constraint or procedures).
--   `db/migrate.py` detects partial 006 installations and refuses `--apply` and `--baseline` (exit 2).
--   Safe manual recovery from a partial 006 state:
--     1. Take a full `mysqldump` backup immediately.
--     2. Either restore your pre-migration backup, OR inspect `information_schema` and complete
--        any missing 006 objects manually using this script as reference (all DDL helpers below
--        verify object state before altering `table_allocation`).
--     3. Run `python db/migrate.py --status` to confirm 006 is completely present, then
--        `python db/migrate.py --baseline` to record `006_waiting_lists`.
--
-- Provisional waiting-list defaults (pending confirmation from Mohamed & Abuzar):
--   * 10-minute offer deadline
--   * FIFO among compatible WAITING entries (created_at ASC, id ASC, guests <= table.capacity)
--   * waitlist_join returns TABLE_AVAILABLE when a fitting table is currently free
--   * Outstanding unexpired waitlist offers block conflicting bookings across restaurants
--   * Single-offer-per-entry lifecycle: declined/expired entries close permanently and cascade
--   * Alerts are written to `notification` only (no waitlist outbox rows until multi-event support)

DELIMITER $$

DROP PROCEDURE IF EXISTS _mig006_check_prerequisites$$
CREATE PROCEDURE _mig006_check_prerequisites()
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM information_schema.TABLES
        WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'group_booking'
    ) OR NOT EXISTS (
        SELECT 1 FROM information_schema.TABLES
        WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'group_member'
    ) OR NOT EXISTS (
        SELECT 1 FROM information_schema.TABLES
        WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'notification'
    ) OR NOT EXISTS (
        SELECT 1 FROM information_schema.COLUMNS
        WHERE TABLE_SCHEMA = DATABASE()
          AND TABLE_NAME = 'table_allocation'
          AND COLUMN_NAME = 'group_id'
    ) OR NOT EXISTS (
        SELECT 1 FROM information_schema.TABLES
        WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'event_outbox'
    ) THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Migration 006 requires migrations 004 and 005 to be applied first';
    END IF;
END$$

DELIMITER ;

CALL _mig006_check_prerequisites();
DROP PROCEDURE IF EXISTS _mig006_check_prerequisites;

CREATE TABLE IF NOT EXISTS waitlist_entry (
    id BIGINT PRIMARY KEY AUTO_INCREMENT,
    request_id VARCHAR(100) NOT NULL UNIQUE,
    restaurant_id BIGINT NOT NULL,
    slot_id BIGINT NOT NULL,
    customer_id BIGINT NOT NULL,
    guests INT NOT NULL,
    status ENUM('WAITING', 'OFFERED', 'ACCEPTED', 'CANCELLED', 'EXPIRED') NOT NULL DEFAULT 'WAITING',
    created_at DATETIME(6) NOT NULL DEFAULT CURRENT_TIMESTAMP(6),
    updated_at DATETIME(6) NOT NULL DEFAULT CURRENT_TIMESTAMP(6) ON UPDATE CURRENT_TIMESTAMP(6),
    active_flag TINYINT GENERATED ALWAYS AS (IF(status IN ('WAITING', 'OFFERED'), 1, NULL)) STORED,
    FOREIGN KEY (restaurant_id, slot_id) REFERENCES restaurant_slot(restaurant_id, slot_id),
    FOREIGN KEY (customer_id) REFERENCES app_user(id),
    UNIQUE KEY uq_waitlist_active (customer_id, restaurant_id, slot_id, active_flag),
    INDEX idx_waitlist_fifo (restaurant_id, slot_id, status, created_at, id),
    INDEX idx_waitlist_customer (customer_id, status, created_at),
    CHECK (guests > 0)
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS waitlist_offer (
    id BIGINT PRIMARY KEY AUTO_INCREMENT,
    entry_id BIGINT NOT NULL UNIQUE,
    restaurant_id BIGINT NOT NULL,
    slot_id BIGINT NOT NULL,
    table_id BIGINT NOT NULL,
    customer_id BIGINT NOT NULL,
    guests INT NOT NULL,
    status ENUM('OFFERED', 'ACCEPTED', 'DECLINED', 'EXPIRED') NOT NULL DEFAULT 'OFFERED',
    deadline_at DATETIME(6) NOT NULL,
    reservation_id BIGINT NULL UNIQUE,
    created_at DATETIME(6) NOT NULL DEFAULT CURRENT_TIMESTAMP(6),
    responded_at DATETIME(6) NULL,
    active_flag TINYINT GENERATED ALWAYS AS (IF(status = 'OFFERED', 1, NULL)) STORED,
    FOREIGN KEY (entry_id) REFERENCES waitlist_entry(id),
    FOREIGN KEY (restaurant_id, slot_id) REFERENCES restaurant_slot(restaurant_id, slot_id),
    FOREIGN KEY (table_id) REFERENCES dining_table(id),
    FOREIGN KEY (customer_id) REFERENCES app_user(id),
    FOREIGN KEY (reservation_id) REFERENCES reservation(id),
    UNIQUE KEY uq_waitlist_offer_member_slot (customer_id, slot_id, active_flag),
    INDEX idx_offer_restaurant_status (restaurant_id, status, deadline_at),
    CHECK (guests > 0)
) ENGINE=InnoDB;

DELIMITER $$

DROP PROCEDURE IF EXISTS _mig006_upgrade_table_allocation$$
CREATE PROCEDURE _mig006_upgrade_table_allocation()
BEGIN
    DECLARE v_has_offer_col INT DEFAULT 0;
    DECLARE v_has_3way_chk INT DEFAULT 0;
    DECLARE v_chk_name VARCHAR(128) DEFAULT NULL;
    DECLARE v_chk_clause TEXT DEFAULT NULL;
    DECLARE v_done INT DEFAULT 0;
    DECLARE CONTINUE HANDLER FOR NOT FOUND SET v_done = 1;

    -- 1. Add offer_id column, UNIQUE key, and FK without touching existing rows or keys
    SELECT COUNT(*) INTO v_has_offer_col
    FROM information_schema.COLUMNS
    WHERE TABLE_SCHEMA = DATABASE()
      AND TABLE_NAME = 'table_allocation'
      AND COLUMN_NAME = 'offer_id';

    IF v_has_offer_col = 0 THEN
        ALTER TABLE table_allocation
            ADD COLUMN offer_id BIGINT NULL AFTER group_id,
            ADD UNIQUE KEY uq_alloc_offer (offer_id),
            ADD CONSTRAINT fk_alloc_offer FOREIGN KEY (offer_id) REFERENCES waitlist_offer(id);
    END IF;

    -- 2. Verify and drop ONLY legacy 2-way owner CHECK constraint(s) on table_allocation
    --    (handles both auto-named `table_allocation_chk_1` and named `chk_alloc_owner`;
    --    never drops unrelated CHECK constraints).
    drop_legacy_chk: LOOP
        SET v_done = 0;
        SET v_chk_name = NULL;
        SET v_chk_clause = NULL;

        SELECT tc.CONSTRAINT_NAME, cc.CHECK_CLAUSE
        INTO v_chk_name, v_chk_clause
        FROM information_schema.TABLE_CONSTRAINTS tc
        JOIN information_schema.CHECK_CONSTRAINTS cc
          ON cc.CONSTRAINT_SCHEMA = tc.CONSTRAINT_SCHEMA
         AND cc.CONSTRAINT_NAME = tc.CONSTRAINT_NAME
        WHERE tc.TABLE_SCHEMA = DATABASE()
          AND tc.TABLE_NAME = 'table_allocation'
          AND tc.CONSTRAINT_TYPE = 'CHECK'
          AND LOWER(cc.CHECK_CLAUSE) LIKE '%reservation_id%'
          AND LOWER(cc.CHECK_CLAUSE) LIKE '%group_id%'
          AND LOWER(cc.CHECK_CLAUSE) LIKE '%is not null%'
          AND LOWER(cc.CHECK_CLAUSE) LIKE '%is null%'
          AND LOWER(cc.CHECK_CLAUSE) NOT LIKE '%offer_id%'
        ORDER BY tc.CONSTRAINT_NAME
        LIMIT 1;

        IF v_done = 1 OR v_chk_name IS NULL THEN
            LEAVE drop_legacy_chk;
        END IF;

        SET @drop_chk_sql = CONCAT(
            'ALTER TABLE table_allocation DROP CHECK `',
            REPLACE(v_chk_name, '`', '``'),
            '`'
        );
        PREPARE drop_chk_stmt FROM @drop_chk_sql;
        EXECUTE drop_chk_stmt;
        DEALLOCATE PREPARE drop_chk_stmt;
    END LOOP;

    -- 3. Add 3-way exclusive owner CHECK constraint if not already present
    SELECT COUNT(*) INTO v_has_3way_chk
    FROM information_schema.TABLE_CONSTRAINTS tc
    JOIN information_schema.CHECK_CONSTRAINTS cc
      ON cc.CONSTRAINT_SCHEMA = tc.CONSTRAINT_SCHEMA
     AND cc.CONSTRAINT_NAME = tc.CONSTRAINT_NAME
    WHERE tc.TABLE_SCHEMA = DATABASE()
      AND tc.TABLE_NAME = 'table_allocation'
      AND tc.CONSTRAINT_TYPE = 'CHECK'
      AND LOWER(cc.CHECK_CLAUSE) LIKE '%reservation_id%'
      AND LOWER(cc.CHECK_CLAUSE) LIKE '%group_id%'
      AND LOWER(cc.CHECK_CLAUSE) LIKE '%offer_id%';

    IF v_has_3way_chk = 0 THEN
        ALTER TABLE table_allocation
            ADD CONSTRAINT chk_alloc_owner CHECK (
                (reservation_id IS NOT NULL AND group_id IS NULL AND offer_id IS NULL)
                OR (reservation_id IS NULL AND group_id IS NOT NULL AND offer_id IS NULL)
                OR (reservation_id IS NULL AND group_id IS NULL AND offer_id IS NOT NULL)
            );
    END IF;
END$$

DELIMITER ;

CALL _mig006_upgrade_table_allocation();
DROP PROCEDURE IF EXISTS _mig006_upgrade_table_allocation;

-- Stored procedures below match db/booking_commands.sql verbatim.

-- GatherSeat authoritative MySQL 8.4 stored procedures.
--
-- Unified Global Lock Hierarchy (prevents deadlocks across ordinary, group, and waitlist paths):
--   Level 1: restaurant_slot (restaurant_id, slot_id) FOR UPDATE
--   Level 2: Aggregate row FOR UPDATE (reservation | group_booking | waitlist_offer | waitlist_entry)
--   Level 3: app_user (target customer_id) FOR UPDATE (only for the customer claiming/promoted)
--   Level 4: command_result (request_id) & child writes (group_member, waitlist_*, table_allocation, notification)
--
-- Provisional waiting-list defaults (flagged for Mohamed & Abuzar review):
--   * 10-minute offer deadline (NOW(6) + INTERVAL 10 MINUTE)
--   * FIFO among compatible WAITING entries (created_at ASC, id ASC, guests <= table.capacity)
--   * waitlist_join returns TABLE_AVAILABLE when a fitting table is currently free
--   * Outstanding unexpired waitlist offers block conflicting bookings for the same customer & slot
--   * Single-offer lifecycle: declined or expired entries close permanently and cascade to next waiter
--   * Alerts are written to MySQL `notification` only (waitlist outbox deferred until multi-type support)

DELIMITER $$

-- Internal transactional helper: must ONLY be called inside an open transaction whose caller
-- already holds `restaurant_slot(p_restaurant_id, p_slot_id) FOR UPDATE` and has deleted the
-- previous table_allocation row for (p_table_id, p_slot_id).
DROP PROCEDURE IF EXISTS waitlist_promote_table$$
CREATE PROCEDURE waitlist_promote_table(
    IN p_restaurant_id BIGINT,
    IN p_slot_id BIGINT,
    IN p_table_id BIGINT,
    OUT p_offer_id BIGINT
)
promote: BEGIN
    DECLARE v_slot_start DATETIME DEFAULT NULL;
    DECLARE v_capacity INT DEFAULT NULL;
    DECLARE v_rest_name VARCHAR(150) DEFAULT NULL;
    DECLARE v_last_created DATETIME(6) DEFAULT NULL;
    DECLARE v_last_id BIGINT DEFAULT 0;
    DECLARE v_cand_entry_id BIGINT DEFAULT NULL;
    DECLARE v_cand_user BIGINT DEFAULT NULL;
    DECLARE v_cand_guests INT DEFAULT NULL;
    DECLARE v_cand_created DATETIME(6) DEFAULT NULL;
    DECLARE v_locked_user BIGINT DEFAULT NULL;
    DECLARE v_conflict INT DEFAULT 0;

    SET p_offer_id = NULL;

    IF p_restaurant_id IS NULL OR p_slot_id IS NULL OR p_table_id IS NULL THEN
        LEAVE promote;
    END IF;

    SELECT starts_at INTO v_slot_start
    FROM dining_slot
    WHERE id = p_slot_id;

    IF v_slot_start IS NULL OR v_slot_start <= NOW() THEN
        LEAVE promote;
    END IF;

    SELECT capacity INTO v_capacity
    FROM dining_table
    WHERE id = p_table_id AND restaurant_id = p_restaurant_id;

    IF v_capacity IS NULL THEN
        LEAVE promote;
    END IF;

    -- Do not promote if table is already allocated
    IF EXISTS (SELECT 1 FROM table_allocation WHERE table_id = p_table_id AND slot_id = p_slot_id) THEN
        LEAVE promote;
    END IF;

    SELECT name INTO v_rest_name FROM restaurant WHERE id = p_restaurant_id;

    promo_loop: LOOP
        SET v_cand_entry_id = NULL;
        SET v_cand_user = NULL;
        SET v_cand_guests = NULL;
        SET v_cand_created = NULL;

        SELECT e.id, e.customer_id, e.guests, e.created_at
        INTO v_cand_entry_id, v_cand_user, v_cand_guests, v_cand_created
        FROM waitlist_entry e
        WHERE e.restaurant_id = p_restaurant_id
          AND e.slot_id = p_slot_id
          AND e.status = 'WAITING'
          AND e.guests <= v_capacity
          AND (
              v_last_created IS NULL
              OR e.created_at > v_last_created
              OR (e.created_at = v_last_created AND e.id > v_last_id)
          )
          AND NOT EXISTS (
              SELECT 1 FROM reservation r
              WHERE r.customer_id = e.customer_id
                AND r.slot_id = p_slot_id
                AND r.status = 'CONFIRMED'
          )
          AND NOT EXISTS (
              SELECT 1 FROM group_member gm
              JOIN group_booking g ON g.id = gm.group_id
              WHERE gm.user_id = e.customer_id
                AND gm.response = 'ACCEPTED'
                AND g.slot_id = p_slot_id
                AND (g.status = 'CONFIRMED' OR (g.status = 'PENDING' AND g.deadline_at > NOW(6)))
          )
          AND NOT EXISTS (
              SELECT 1 FROM waitlist_offer wo
              WHERE wo.customer_id = e.customer_id
                AND wo.slot_id = p_slot_id
                AND wo.status = 'OFFERED'
                AND wo.deadline_at > NOW(6)
          )
        ORDER BY e.created_at ASC, e.id ASC
        LIMIT 1
        FOR UPDATE;

        IF v_cand_entry_id IS NULL THEN
            LEAVE promo_loop;
        END IF;

        SET v_last_created = v_cand_created;
        SET v_last_id = v_cand_entry_id;

        -- Level 3: lock candidate customer and re-verify cross-restaurant conflicts authoritatively
        SET v_locked_user = NULL;
        SELECT id INTO v_locked_user
        FROM app_user
        WHERE id = v_cand_user AND role = 'CUSTOMER'
        FOR UPDATE;

        IF v_locked_user IS NULL THEN
            ITERATE promo_loop;
        END IF;

        SET v_conflict = 0;
        SELECT COUNT(*) INTO v_conflict
        FROM reservation
        WHERE customer_id = v_cand_user AND slot_id = p_slot_id AND status = 'CONFIRMED';

        IF v_conflict = 0 THEN
            SELECT COUNT(*) INTO v_conflict
            FROM group_member gm
            JOIN group_booking g ON g.id = gm.group_id
            WHERE gm.user_id = v_cand_user
              AND gm.response = 'ACCEPTED'
              AND g.slot_id = p_slot_id
              AND (g.status = 'CONFIRMED' OR (g.status = 'PENDING' AND g.deadline_at > NOW(6)));
        END IF;

        IF v_conflict = 0 THEN
            SELECT COUNT(*) INTO v_conflict
            FROM waitlist_offer wo
            WHERE wo.customer_id = v_cand_user
              AND wo.slot_id = p_slot_id
              AND wo.status = 'OFFERED'
              AND wo.deadline_at > NOW(6);
        END IF;

        IF v_conflict > 0 THEN
            ITERATE promo_loop;
        END IF;

        -- Also ensure no stale (overdue but uncleaned) OFFERED row blocks uq_waitlist_offer_member_slot
        IF EXISTS (
            SELECT 1 FROM waitlist_offer wo
            WHERE wo.customer_id = v_cand_user
              AND wo.slot_id = p_slot_id
              AND wo.status = 'OFFERED'
        ) THEN
            ITERATE promo_loop;
        END IF;

        UPDATE waitlist_entry
        SET status = 'OFFERED'
        WHERE id = v_cand_entry_id;

        INSERT INTO waitlist_offer (
            entry_id, restaurant_id, slot_id, table_id, customer_id, guests, status, deadline_at
        )
        VALUES (
            v_cand_entry_id, p_restaurant_id, p_slot_id, p_table_id, v_cand_user,
            v_cand_guests, 'OFFERED', NOW(6) + INTERVAL 10 MINUTE
        );
        SET p_offer_id = LAST_INSERT_ID();

        INSERT INTO table_allocation (offer_id, table_id, slot_id)
        VALUES (p_offer_id, p_table_id, p_slot_id);

        INSERT INTO notification (user_id, type, message, link)
        VALUES (
            v_cand_user,
            'WAITLIST_OFFER',
            CONCAT('A table opened up at ', COALESCE(v_rest_name, 'the restaurant'), '. Accept within 10 minutes.'),
            '/my-bookings.jsp'
        );

        LEAVE promo_loop;
    END LOOP;
END$$


DROP PROCEDURE IF EXISTS book_table$$
CREATE PROCEDURE book_table(
    IN p_request_id VARCHAR(100),
    IN p_customer_id BIGINT,
    IN p_restaurant_id BIGINT,
    IN p_slot_id BIGINT,
    IN p_guests INT
)
proc: BEGIN
    DECLARE v_table_id BIGINT DEFAULT NULL;
    DECLARE v_reservation_id BIGINT DEFAULT NULL;
    DECLARE v_locked_customer BIGINT DEFAULT NULL;
    DECLARE v_existing_customer BIGINT DEFAULT NULL;
    DECLARE v_existing_fingerprint CHAR(64);
    DECLARE v_existing_result VARCHAR(40);
    DECLARE v_existing_payload JSON;
    DECLARE v_fingerprint CHAR(64);
    DECLARE v_slot_offered INT DEFAULT 0;
    DECLARE v_slot_start DATETIME DEFAULT NULL;
    DECLARE v_member_conflict INT DEFAULT 0;
    DECLARE v_outcome VARCHAR(40) DEFAULT NULL;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    SET v_fingerprint = SHA2(
        JSON_ARRAY(p_customer_id, p_restaurant_id, p_slot_id, p_guests),
        256
    );

    IF p_request_id IS NULL OR p_request_id = ''
       OR p_customer_id IS NULL
       OR p_restaurant_id IS NULL
       OR p_slot_id IS NULL
       OR p_guests IS NULL OR p_guests <= 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Invalid booking parameters';
    END IF;

    START TRANSACTION;

    -- Level 1: lock restaurant_slot
    SELECT COUNT(*) INTO v_slot_offered
    FROM restaurant_slot
    WHERE restaurant_id = p_restaurant_id
      AND slot_id = p_slot_id
    FOR UPDATE;

    -- Level 3: lock customer
    SELECT id INTO v_locked_customer
    FROM app_user
    WHERE id = p_customer_id AND role = 'CUSTOMER'
    FOR UPDATE;

    IF v_locked_customer IS NULL THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Customer does not exist';
    END IF;

    -- Level 4: register request / check replay
    INSERT INTO command_result (
        request_id, customer_id, operation,
        request_fingerprint, result_code
    )
    VALUES (
        p_request_id, p_customer_id, 'book',
        v_fingerprint, NULL
    )
    ON DUPLICATE KEY UPDATE id = LAST_INSERT_ID(id);

    SELECT customer_id, request_fingerprint,
           result_code, result_payload
    INTO v_existing_customer, v_existing_fingerprint,
         v_existing_result, v_existing_payload
    FROM command_result
    WHERE request_id = p_request_id
    FOR UPDATE;

    IF v_existing_customer <> p_customer_id
       OR v_existing_fingerprint <> v_fingerprint THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Request ID reused with different parameters';
    END IF;

    IF v_existing_result IS NOT NULL THEN
        COMMIT;
        SELECT v_existing_payload AS result;
        LEAVE proc;
    END IF;

    IF v_slot_offered > 0 THEN
        SELECT starts_at INTO v_slot_start
        FROM dining_slot
        WHERE id = p_slot_id;
    END IF;

    IF v_slot_offered = 0 OR v_slot_start IS NULL OR v_slot_start <= NOW() THEN
        SET v_outcome = 'SLOT_UNAVAILABLE';
    END IF;

    -- 3-way conflict check: ordinary reservation, active accepted group, or active unexpired waitlist offer
    IF v_outcome IS NULL THEN
        SELECT COUNT(*) INTO v_member_conflict
        FROM reservation
        WHERE customer_id = p_customer_id
          AND slot_id = p_slot_id
          AND status = 'CONFIRMED';

        IF v_member_conflict = 0 THEN
            SELECT COUNT(*) INTO v_member_conflict
            FROM group_member gm
            JOIN group_booking g ON g.id = gm.group_id
            WHERE gm.user_id = p_customer_id
              AND gm.response = 'ACCEPTED'
              AND g.slot_id = p_slot_id
              AND (g.status = 'CONFIRMED' OR (g.status = 'PENDING' AND g.deadline_at > NOW(6)));
        END IF;

        IF v_member_conflict = 0 THEN
            SELECT COUNT(*) INTO v_member_conflict
            FROM waitlist_offer wo
            WHERE wo.customer_id = p_customer_id
              AND wo.slot_id = p_slot_id
              AND wo.status = 'OFFERED'
              AND wo.deadline_at > NOW(6);
        END IF;

        IF v_member_conflict > 0 THEN
            SET v_outcome = 'MEMBER_SLOT_CONFLICT';
        END IF;
    END IF;

    -- smallest free table that fits (ties: lowest id)
    IF v_outcome IS NULL THEN
        SELECT t.id INTO v_table_id
        FROM dining_table t
        WHERE t.restaurant_id = p_restaurant_id
          AND t.capacity >= p_guests
          AND NOT EXISTS (
              SELECT 1 FROM table_allocation a
              WHERE a.table_id = t.id
                AND a.slot_id = p_slot_id
          )
        ORDER BY t.capacity, t.id
        LIMIT 1;

        IF v_table_id IS NULL THEN
            SET v_outcome = 'NO_TABLE';
        END IF;
    END IF;

    IF v_outcome IS NOT NULL THEN
        ROLLBACK;
        SELECT JSON_OBJECT('code', v_outcome) AS result;
        LEAVE proc;
    END IF;

    INSERT INTO reservation (
        request_id, customer_id, table_id,
        slot_id, guests, status
    )
    VALUES (
        p_request_id, p_customer_id, v_table_id,
        p_slot_id, p_guests, 'CONFIRMED'
    );

    SET v_reservation_id = LAST_INSERT_ID();

    INSERT INTO table_allocation (
        reservation_id, table_id, slot_id
    )
    VALUES (
        v_reservation_id, v_table_id, p_slot_id
    );

    UPDATE command_result
    SET result_code = 'CONFIRMED',
        reservation_id = v_reservation_id,
        result_payload = JSON_OBJECT(
            'code', 'CONFIRMED',
            'reservation_id', v_reservation_id,
            'table_id', v_table_id
        )
    WHERE request_id = p_request_id;

    COMMIT;

    SELECT JSON_OBJECT(
        'code', 'CONFIRMED',
        'reservation_id', v_reservation_id,
        'table_id', v_table_id
    ) AS result;
END$$


DROP PROCEDURE IF EXISTS cancel_booking$$
CREATE PROCEDURE cancel_booking(
    IN p_reservation_id BIGINT,
    IN p_customer_id BIGINT
)
BEGIN
    DECLARE v_pre_rest BIGINT DEFAULT NULL;
    DECLARE v_pre_slot BIGINT DEFAULT NULL;
    DECLARE v_rs_lock BIGINT DEFAULT NULL;
    DECLARE v_status VARCHAR(20) DEFAULT NULL;
    DECLARE v_reservation BIGINT DEFAULT NULL;
    DECLARE v_table_id BIGINT DEFAULT NULL;
    DECLARE v_slot_id BIGINT DEFAULT NULL;
    DECLARE v_promoted_offer BIGINT DEFAULT NULL;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    IF p_reservation_id IS NULL
       OR p_customer_id IS NULL THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Invalid cancellation parameters';
    END IF;

    -- Non-locking lookup of immutable (restaurant_id, slot_id) for Level 1 lock
    SELECT t.restaurant_id, r.slot_id
    INTO v_pre_rest, v_pre_slot
    FROM reservation r
    JOIN dining_table t ON t.id = r.table_id
    WHERE r.id = p_reservation_id;

    START TRANSACTION;

    IF v_pre_rest IS NOT NULL THEN
        SELECT restaurant_id INTO v_rs_lock
        FROM restaurant_slot
        WHERE restaurant_id = v_pre_rest AND slot_id = v_pre_slot
        FOR UPDATE;
    END IF;

    SELECT id, status, table_id, slot_id
    INTO v_reservation, v_status, v_table_id, v_slot_id
    FROM reservation
    WHERE id = p_reservation_id
      AND customer_id = p_customer_id
    FOR UPDATE;

    IF v_reservation IS NULL THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Reservation not found or access denied';
    END IF;

    IF v_status = 'CANCELLED' THEN
        COMMIT;
        SELECT 'ALREADY_CANCELLED' AS result;
    ELSE
        UPDATE reservation
        SET status = 'CANCELLED'
        WHERE id = p_reservation_id;

        UPDATE group_booking
        SET status = 'CANCELLED'
        WHERE reservation_id = p_reservation_id
          AND status = 'CONFIRMED';

        DELETE FROM table_allocation
        WHERE reservation_id = p_reservation_id;

        IF v_pre_rest IS NOT NULL THEN
            CALL waitlist_promote_table(v_pre_rest, v_slot_id, v_table_id, v_promoted_offer);
        END IF;

        COMMIT;
        SELECT 'CANCELLED' AS result;
    END IF;
END$$


DROP PROCEDURE IF EXISTS group_create$$
CREATE PROCEDURE group_create(
    IN p_request_id VARCHAR(100),
    IN p_actor_id BIGINT,
    IN p_restaurant_id BIGINT,
    IN p_slot_id BIGINT,
    IN p_invitees_json JSON
)
proc: BEGIN
    DECLARE v_locked_customer BIGINT DEFAULT NULL;
    DECLARE v_existing_customer BIGINT DEFAULT NULL;
    DECLARE v_existing_fingerprint CHAR(64);
    DECLARE v_existing_result VARCHAR(40);
    DECLARE v_existing_payload JSON;
    DECLARE v_fingerprint CHAR(64);
    DECLARE v_slot_offered INT DEFAULT 0;
    DECLARE v_slot_start DATETIME DEFAULT NULL;
    DECLARE v_invite_count INT DEFAULT 0;
    DECLARE v_found_count INT DEFAULT 0;
    DECLARE v_self_invited INT DEFAULT 0;
    DECLARE v_member_conflict INT DEFAULT 0;
    DECLARE v_table_id BIGINT DEFAULT NULL;
    DECLARE v_group_id BIGINT DEFAULT NULL;
    DECLARE v_guests INT DEFAULT 0;
    DECLARE v_outcome VARCHAR(40) DEFAULT NULL;
    DECLARE v_payload JSON DEFAULT NULL;
    DECLARE v_rest_name VARCHAR(150);

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    IF p_request_id IS NULL OR p_request_id = ''
       OR p_actor_id IS NULL OR p_actor_id <= 0
       OR p_restaurant_id IS NULL OR p_restaurant_id <= 0
       OR p_slot_id IS NULL OR p_slot_id <= 0
       OR p_invitees_json IS NULL OR JSON_TYPE(p_invitees_json) <> 'ARRAY' THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Invalid group creation parameters';
    END IF;

    SET v_invite_count = JSON_LENGTH(p_invitees_json);
    IF v_invite_count < 1 OR v_invite_count > 19 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Invalid number of invitees';
    END IF;

    SET v_fingerprint = SHA2(
        JSON_ARRAY('group_create', p_actor_id, p_restaurant_id, p_slot_id, p_invitees_json),
        256
    );

    START TRANSACTION;

    -- Level 1: lock restaurant_slot
    SELECT COUNT(*) INTO v_slot_offered
    FROM restaurant_slot
    WHERE restaurant_id = p_restaurant_id AND slot_id = p_slot_id
    FOR UPDATE;

    -- Level 3: lock organizer customer
    SELECT id INTO v_locked_customer
    FROM app_user
    WHERE id = p_actor_id AND role = 'CUSTOMER'
    FOR UPDATE;

    IF v_locked_customer IS NULL THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Customer does not exist';
    END IF;

    -- Level 4: command_result replay / mismatch check
    INSERT INTO command_result (
        request_id, customer_id, operation, request_fingerprint, result_code
    )
    VALUES (
        p_request_id, p_actor_id, 'group_create', v_fingerprint, NULL
    )
    ON DUPLICATE KEY UPDATE id = LAST_INSERT_ID(id);

    SELECT customer_id, request_fingerprint, result_code, result_payload
    INTO v_existing_customer, v_existing_fingerprint, v_existing_result, v_existing_payload
    FROM command_result
    WHERE request_id = p_request_id
    FOR UPDATE;

    IF v_existing_customer <> p_actor_id OR v_existing_fingerprint <> v_fingerprint THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Request ID reused with different parameters';
    END IF;

    IF v_existing_result IS NOT NULL THEN
        COMMIT;
        SELECT v_existing_payload AS result;
        LEAVE proc;
    END IF;

    IF v_slot_offered > 0 THEN
        SELECT starts_at INTO v_slot_start FROM dining_slot WHERE id = p_slot_id;
    END IF;

    IF v_slot_offered = 0 OR v_slot_start IS NULL OR v_slot_start <= NOW() THEN
        SET v_outcome = 'SLOT_UNAVAILABLE';
        SET v_payload = JSON_OBJECT('code', 'SLOT_UNAVAILABLE');
    END IF;

    IF v_outcome IS NULL THEN
        SELECT COUNT(DISTINCT u.id),
               COALESCE(SUM(CASE WHEN u.id = p_actor_id THEN 1 ELSE 0 END), 0)
        INTO v_found_count, v_self_invited
        FROM JSON_TABLE(p_invitees_json, '$[*]' COLUMNS (email VARCHAR(255) PATH '$')) j
        JOIN app_user u ON LOWER(u.email) = LOWER(TRIM(j.email)) AND u.role = 'CUSTOMER';

        IF v_found_count <> v_invite_count OR v_self_invited > 0 THEN
            SET v_outcome = 'UNKNOWN_INVITEE';
            SET v_payload = JSON_OBJECT('code', 'UNKNOWN_INVITEE');
        END IF;
    END IF;

    IF v_outcome IS NULL THEN
        SELECT COUNT(*) INTO v_member_conflict
        FROM reservation
        WHERE customer_id = p_actor_id AND slot_id = p_slot_id AND status = 'CONFIRMED';

        IF v_member_conflict = 0 THEN
            SELECT COUNT(*) INTO v_member_conflict
            FROM group_member gm
            JOIN group_booking g ON g.id = gm.group_id
            WHERE gm.user_id = p_actor_id
              AND gm.response = 'ACCEPTED'
              AND g.slot_id = p_slot_id
              AND (g.status = 'CONFIRMED' OR (g.status = 'PENDING' AND g.deadline_at > NOW(6)));
        END IF;

        IF v_member_conflict = 0 THEN
            SELECT COUNT(*) INTO v_member_conflict
            FROM waitlist_offer wo
            WHERE wo.customer_id = p_actor_id
              AND wo.slot_id = p_slot_id
              AND wo.status = 'OFFERED'
              AND wo.deadline_at > NOW(6);
        END IF;

        IF v_member_conflict > 0 THEN
            SET v_outcome = 'MEMBER_SLOT_CONFLICT';
            SET v_payload = JSON_OBJECT('code', 'MEMBER_SLOT_CONFLICT');
        END IF;
    END IF;

    SET v_guests = v_invite_count + 1;

    IF v_outcome IS NULL THEN
        SELECT t.id INTO v_table_id
        FROM dining_table t
        WHERE t.restaurant_id = p_restaurant_id
          AND t.capacity >= v_guests
          AND NOT EXISTS (
              SELECT 1 FROM table_allocation a
              WHERE a.table_id = t.id AND a.slot_id = p_slot_id
          )
        ORDER BY t.capacity, t.id
        LIMIT 1;

        IF v_table_id IS NULL THEN
            SET v_outcome = 'NO_TABLE';
            SET v_payload = JSON_OBJECT('code', 'NO_TABLE');
        END IF;
    END IF;

    IF v_outcome IS NOT NULL THEN
        UPDATE command_result
        SET result_code = v_outcome, result_payload = v_payload
        WHERE request_id = p_request_id;
        COMMIT;
        SELECT v_payload AS result;
        LEAVE proc;
    END IF;

    INSERT INTO group_booking (
        request_id, restaurant_id, slot_id, organizer_id, table_id, guests, status, deadline_at
    )
    VALUES (
        p_request_id, p_restaurant_id, p_slot_id, p_actor_id, v_table_id, v_guests,
        'PENDING', NOW(6) + INTERVAL 15 MINUTE
    );
    SET v_group_id = LAST_INSERT_ID();

    INSERT INTO group_member (group_id, user_id, response, responded_at)
    VALUES (v_group_id, p_actor_id, 'ACCEPTED', NOW(6));

    INSERT INTO group_member (group_id, user_id, response)
    SELECT DISTINCT v_group_id, u.id, 'INVITED'
    FROM JSON_TABLE(p_invitees_json, '$[*]' COLUMNS (email VARCHAR(255) PATH '$')) j
    JOIN app_user u ON LOWER(u.email) = LOWER(TRIM(j.email)) AND u.role = 'CUSTOMER';

    INSERT INTO table_allocation (group_id, table_id, slot_id)
    VALUES (v_group_id, v_table_id, p_slot_id);

    SELECT name INTO v_rest_name FROM restaurant WHERE id = p_restaurant_id;
    INSERT INTO notification (user_id, type, message, link)
    SELECT gm.user_id, 'GROUP_INVITE',
           CONCAT('You were invited to a group booking at ', COALESCE(v_rest_name, 'a restaurant'), '.'),
           '/groups.jsp'
    FROM group_member gm
    WHERE gm.group_id = v_group_id AND gm.user_id <> p_actor_id;

    SET v_payload = JSON_OBJECT('code', 'GROUP_CREATED', 'group_id', v_group_id, 'guests', v_guests);
    UPDATE command_result
    SET result_code = 'GROUP_CREATED', result_payload = v_payload
    WHERE request_id = p_request_id;

    COMMIT;
    SELECT v_payload AS result;
END$$


DROP PROCEDURE IF EXISTS group_respond$$
CREATE PROCEDURE group_respond(
    IN p_request_id VARCHAR(100),
    IN p_actor_id BIGINT,
    IN p_restaurant_id BIGINT,
    IN p_group_id BIGINT,
    IN p_response VARCHAR(16)
)
proc: BEGIN
    DECLARE v_pre_rest BIGINT DEFAULT NULL;
    DECLARE v_pre_slot BIGINT DEFAULT NULL;
    DECLARE v_rs_lock BIGINT DEFAULT NULL;
    DECLARE v_locked_customer BIGINT DEFAULT NULL;
    DECLARE v_existing_customer BIGINT DEFAULT NULL;
    DECLARE v_existing_fingerprint CHAR(64);
    DECLARE v_existing_result VARCHAR(40);
    DECLARE v_existing_payload JSON;
    DECLARE v_fingerprint CHAR(64);
    DECLARE v_g_id BIGINT DEFAULT NULL;
    DECLARE v_g_rest BIGINT;
    DECLARE v_g_slot BIGINT;
    DECLARE v_g_org BIGINT;
    DECLARE v_g_table BIGINT;
    DECLARE v_g_guests INT;
    DECLARE v_g_status VARCHAR(20);
    DECLARE v_g_deadline DATETIME(6);
    DECLARE v_member_resp VARCHAR(20) DEFAULT NULL;
    DECLARE v_member_conflict INT DEFAULT 0;
    DECLARE v_unaccepted INT DEFAULT 0;
    DECLARE v_reservation_id BIGINT DEFAULT NULL;
    DECLARE v_promoted_offer BIGINT DEFAULT NULL;
    DECLARE v_outcome VARCHAR(40) DEFAULT NULL;
    DECLARE v_payload JSON DEFAULT NULL;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    IF p_request_id IS NULL OR p_request_id = ''
       OR p_actor_id IS NULL OR p_actor_id <= 0
       OR p_restaurant_id IS NULL OR p_restaurant_id <= 0
       OR p_group_id IS NULL OR p_group_id <= 0
       OR p_response NOT IN ('accept', 'decline') THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Invalid group response parameters';
    END IF;

    SET v_fingerprint = SHA2(
        JSON_ARRAY('group_respond', p_actor_id, p_restaurant_id, p_group_id, p_response),
        256
    );

    SELECT restaurant_id, slot_id INTO v_pre_rest, v_pre_slot
    FROM group_booking WHERE id = p_group_id;

    START TRANSACTION;

    -- Level 1: lock restaurant_slot
    IF v_pre_rest IS NOT NULL THEN
        SELECT restaurant_id INTO v_rs_lock
        FROM restaurant_slot
        WHERE restaurant_id = v_pre_rest AND slot_id = v_pre_slot
        FOR UPDATE;
    END IF;

    -- Level 2: lock group_booking
    SELECT id, restaurant_id, slot_id, organizer_id, table_id, guests, status, deadline_at
    INTO v_g_id, v_g_rest, v_g_slot, v_g_org, v_g_table, v_g_guests, v_g_status, v_g_deadline
    FROM group_booking
    WHERE id = p_group_id
    FOR UPDATE;

    -- Level 3: lock customer FOR UPDATE only on accept; non-locking validation on decline
    IF p_response = 'accept' THEN
        SELECT id INTO v_locked_customer
        FROM app_user
        WHERE id = p_actor_id AND role = 'CUSTOMER'
        FOR UPDATE;
    ELSE
        SELECT id INTO v_locked_customer
        FROM app_user
        WHERE id = p_actor_id AND role = 'CUSTOMER';
    END IF;

    IF v_locked_customer IS NULL THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Customer does not exist';
    END IF;

    -- Level 4: command_result replay / mismatch check
    INSERT INTO command_result (
        request_id, customer_id, operation, request_fingerprint, result_code
    )
    VALUES (
        p_request_id, p_actor_id, 'group_respond', v_fingerprint, NULL
    )
    ON DUPLICATE KEY UPDATE id = LAST_INSERT_ID(id);

    SELECT customer_id, request_fingerprint, result_code, result_payload
    INTO v_existing_customer, v_existing_fingerprint, v_existing_result, v_existing_payload
    FROM command_result
    WHERE request_id = p_request_id
    FOR UPDATE;

    IF v_existing_customer <> p_actor_id OR v_existing_fingerprint <> v_fingerprint THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Request ID reused with different parameters';
    END IF;

    IF v_existing_result IS NOT NULL THEN
        COMMIT;
        SELECT v_existing_payload AS result;
        LEAVE proc;
    END IF;

    IF v_g_id IS NULL OR v_g_rest <> p_restaurant_id THEN
        SET v_outcome = 'GROUP_CLOSED';
        SET v_payload = JSON_OBJECT('code', 'GROUP_CLOSED');
    END IF;

    IF v_outcome IS NULL THEN
        SELECT response INTO v_member_resp
        FROM group_member
        WHERE group_id = p_group_id AND user_id = p_actor_id
        FOR UPDATE;

        IF v_member_resp IS NULL OR p_actor_id = v_g_org THEN
            SET v_outcome = 'NOT_INVITED';
            SET v_payload = JSON_OBJECT('code', 'NOT_INVITED');
        ELSEIF v_g_status = 'PENDING' AND v_g_deadline <= NOW(6) THEN
            UPDATE group_booking SET status = 'EXPIRED' WHERE id = p_group_id;
            DELETE FROM table_allocation WHERE group_id = p_group_id;
            INSERT INTO notification (user_id, type, message, link)
            SELECT user_id, 'GROUP_EXPIRED', 'A group table hold expired before confirmation.', '/groups.jsp'
            FROM group_member WHERE group_id = p_group_id;
            CALL waitlist_promote_table(v_g_rest, v_g_slot, v_g_table, v_promoted_offer);
            SET v_outcome = 'GROUP_EXPIRED';
            SET v_payload = JSON_OBJECT('code', 'GROUP_EXPIRED');
        ELSEIF v_g_status = 'EXPIRED' THEN
            SET v_outcome = 'GROUP_EXPIRED';
            SET v_payload = JSON_OBJECT('code', 'GROUP_EXPIRED');
        ELSEIF v_g_status <> 'PENDING' OR v_member_resp <> 'INVITED' THEN
            SET v_outcome = 'GROUP_CLOSED';
            SET v_payload = JSON_OBJECT('code', 'GROUP_CLOSED');
        END IF;
    END IF;

    IF v_outcome IS NULL AND p_response = 'decline' THEN
        UPDATE group_member
        SET response = 'DECLINED', responded_at = NOW(6)
        WHERE group_id = p_group_id AND user_id = p_actor_id;

        UPDATE group_booking SET status = 'CANCELLED' WHERE id = p_group_id;
        DELETE FROM table_allocation WHERE group_id = p_group_id;

        INSERT INTO notification (user_id, type, message, link)
        SELECT user_id, 'GROUP_CANCELLED', 'A member declined the group invitation and the hold was released.', '/groups.jsp'
        FROM group_member WHERE group_id = p_group_id AND user_id <> p_actor_id;

        CALL waitlist_promote_table(v_g_rest, v_g_slot, v_g_table, v_promoted_offer);

        SET v_outcome = 'RESPONDED';
        SET v_payload = JSON_OBJECT('code', 'RESPONDED', 'group_id', p_group_id, 'guests', v_g_guests);
    ELSEIF v_outcome IS NULL AND p_response = 'accept' THEN
        SELECT COUNT(*) INTO v_member_conflict
        FROM reservation
        WHERE customer_id = p_actor_id AND slot_id = v_g_slot AND status = 'CONFIRMED';

        IF v_member_conflict = 0 THEN
            SELECT COUNT(*) INTO v_member_conflict
            FROM group_member gm
            JOIN group_booking g ON g.id = gm.group_id
            WHERE gm.user_id = p_actor_id
              AND gm.response = 'ACCEPTED'
              AND g.id <> p_group_id
              AND g.slot_id = v_g_slot
              AND (g.status = 'CONFIRMED' OR (g.status = 'PENDING' AND g.deadline_at > NOW(6)));
        END IF;

        IF v_member_conflict = 0 THEN
            SELECT COUNT(*) INTO v_member_conflict
            FROM waitlist_offer wo
            WHERE wo.customer_id = p_actor_id
              AND wo.slot_id = v_g_slot
              AND wo.status = 'OFFERED'
              AND wo.deadline_at > NOW(6);
        END IF;

        IF v_member_conflict > 0 THEN
            SET v_outcome = 'MEMBER_SLOT_CONFLICT';
            SET v_payload = JSON_OBJECT('code', 'MEMBER_SLOT_CONFLICT');
        ELSE
            UPDATE group_member
            SET response = 'ACCEPTED', responded_at = NOW(6)
            WHERE group_id = p_group_id AND user_id = p_actor_id;

            SELECT COUNT(*) INTO v_unaccepted
            FROM group_member
            WHERE group_id = p_group_id AND response <> 'ACCEPTED';

            IF v_unaccepted = 0 THEN
                INSERT INTO reservation (request_id, customer_id, table_id, slot_id, guests, status)
                VALUES (CONCAT('group-', p_group_id), v_g_org, v_g_table, v_g_slot, v_g_guests, 'CONFIRMED');
                SET v_reservation_id = LAST_INSERT_ID();

                UPDATE table_allocation
                SET reservation_id = v_reservation_id, group_id = NULL
                WHERE group_id = p_group_id;

                UPDATE group_booking
                SET status = 'CONFIRMED', reservation_id = v_reservation_id
                WHERE id = p_group_id;

                INSERT INTO notification (user_id, type, message, link)
                SELECT user_id, 'GROUP_CONFIRMED', 'Everyone accepted! Your group booking is confirmed.', '/my-bookings.jsp'
                FROM group_member WHERE group_id = p_group_id;

                SET v_outcome = 'GROUP_CONFIRMED';
                SET v_payload = JSON_OBJECT(
                    'code', 'GROUP_CONFIRMED',
                    'group_id', p_group_id,
                    'reservation_id', v_reservation_id,
                    'guests', v_g_guests
                );
            ELSE
                INSERT INTO notification (user_id, type, message, link)
                VALUES (v_g_org, 'GROUP_RESPONSE', 'A member accepted your group invitation.', '/groups.jsp');

                SET v_outcome = 'RESPONDED';
                SET v_payload = JSON_OBJECT('code', 'RESPONDED', 'group_id', p_group_id, 'guests', v_g_guests);
            END IF;
        END IF;
    END IF;

    UPDATE command_result
    SET result_code = v_outcome, reservation_id = v_reservation_id, result_payload = v_payload
    WHERE request_id = p_request_id;

    COMMIT;
    SELECT v_payload AS result;
END$$


DROP PROCEDURE IF EXISTS group_confirm$$
CREATE PROCEDURE group_confirm(
    IN p_request_id VARCHAR(100),
    IN p_actor_id BIGINT,
    IN p_restaurant_id BIGINT,
    IN p_group_id BIGINT
)
proc: BEGIN
    DECLARE v_pre_rest BIGINT DEFAULT NULL;
    DECLARE v_pre_slot BIGINT DEFAULT NULL;
    DECLARE v_rs_lock BIGINT DEFAULT NULL;
    DECLARE v_locked_customer BIGINT DEFAULT NULL;
    DECLARE v_existing_customer BIGINT DEFAULT NULL;
    DECLARE v_existing_fingerprint CHAR(64);
    DECLARE v_existing_result VARCHAR(40);
    DECLARE v_existing_payload JSON;
    DECLARE v_fingerprint CHAR(64);
    DECLARE v_g_id BIGINT DEFAULT NULL;
    DECLARE v_g_rest BIGINT;
    DECLARE v_g_slot BIGINT;
    DECLARE v_g_org BIGINT;
    DECLARE v_g_table BIGINT;
    DECLARE v_g_guests INT;
    DECLARE v_g_status VARCHAR(20);
    DECLARE v_g_deadline DATETIME(6);
    DECLARE v_g_res BIGINT;
    DECLARE v_unaccepted INT DEFAULT 0;
    DECLARE v_promoted_offer BIGINT DEFAULT NULL;
    DECLARE v_outcome VARCHAR(40) DEFAULT NULL;
    DECLARE v_payload JSON DEFAULT NULL;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    IF p_request_id IS NULL OR p_request_id = ''
       OR p_actor_id IS NULL OR p_actor_id <= 0
       OR p_restaurant_id IS NULL OR p_restaurant_id <= 0
       OR p_group_id IS NULL OR p_group_id <= 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Invalid group confirm parameters';
    END IF;

    SET v_fingerprint = SHA2(
        JSON_ARRAY('group_confirm', p_actor_id, p_restaurant_id, p_group_id),
        256
    );

    SELECT restaurant_id, slot_id INTO v_pre_rest, v_pre_slot
    FROM group_booking WHERE id = p_group_id;

    START TRANSACTION;

    IF v_pre_rest IS NOT NULL THEN
        SELECT restaurant_id INTO v_rs_lock
        FROM restaurant_slot
        WHERE restaurant_id = v_pre_rest AND slot_id = v_pre_slot
        FOR UPDATE;
    END IF;

    SELECT id, restaurant_id, slot_id, organizer_id, table_id, guests, status, deadline_at, reservation_id
    INTO v_g_id, v_g_rest, v_g_slot, v_g_org, v_g_table, v_g_guests, v_g_status, v_g_deadline, v_g_res
    FROM group_booking
    WHERE id = p_group_id
    FOR UPDATE;

    SELECT id INTO v_locked_customer
    FROM app_user
    WHERE id = p_actor_id AND role = 'CUSTOMER';

    IF v_locked_customer IS NULL THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Customer does not exist';
    END IF;

    INSERT INTO command_result (
        request_id, customer_id, operation, request_fingerprint, result_code
    )
    VALUES (
        p_request_id, p_actor_id, 'group_confirm', v_fingerprint, NULL
    )
    ON DUPLICATE KEY UPDATE id = LAST_INSERT_ID(id);

    SELECT customer_id, request_fingerprint, result_code, result_payload
    INTO v_existing_customer, v_existing_fingerprint, v_existing_result, v_existing_payload
    FROM command_result
    WHERE request_id = p_request_id
    FOR UPDATE;

    IF v_existing_customer <> p_actor_id OR v_existing_fingerprint <> v_fingerprint THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Request ID reused with different parameters';
    END IF;

    IF v_existing_result IS NOT NULL THEN
        COMMIT;
        SELECT v_existing_payload AS result;
        LEAVE proc;
    END IF;

    IF v_g_id IS NULL OR v_g_rest <> p_restaurant_id THEN
        SET v_outcome = 'GROUP_CLOSED';
        SET v_payload = JSON_OBJECT('code', 'GROUP_CLOSED');
    ELSEIF v_g_org <> p_actor_id THEN
        SET v_outcome = 'NOT_ORGANIZER';
        SET v_payload = JSON_OBJECT('code', 'NOT_ORGANIZER');
    ELSEIF v_g_status = 'CONFIRMED' THEN
        SET v_outcome = 'GROUP_CONFIRMED';
        SET v_payload = JSON_OBJECT(
            'code', 'GROUP_CONFIRMED',
            'group_id', p_group_id,
            'reservation_id', v_g_res,
            'guests', v_g_guests
        );
    ELSEIF v_g_status = 'PENDING' AND v_g_deadline <= NOW(6) THEN
        UPDATE group_booking SET status = 'EXPIRED' WHERE id = p_group_id;
        DELETE FROM table_allocation WHERE group_id = p_group_id;
        INSERT INTO notification (user_id, type, message, link)
        SELECT user_id, 'GROUP_EXPIRED', 'A group table hold expired before confirmation.', '/groups.jsp'
        FROM group_member WHERE group_id = p_group_id;
        CALL waitlist_promote_table(v_g_rest, v_g_slot, v_g_table, v_promoted_offer);
        SET v_outcome = 'GROUP_EXPIRED';
        SET v_payload = JSON_OBJECT('code', 'GROUP_EXPIRED');
    ELSEIF v_g_status = 'EXPIRED' THEN
        SET v_outcome = 'GROUP_EXPIRED';
        SET v_payload = JSON_OBJECT('code', 'GROUP_EXPIRED');
    ELSEIF v_g_status <> 'PENDING' THEN
        SET v_outcome = 'GROUP_CLOSED';
        SET v_payload = JSON_OBJECT('code', 'GROUP_CLOSED');
    ELSE
        SELECT COUNT(*) INTO v_unaccepted
        FROM group_member
        WHERE group_id = p_group_id AND response <> 'ACCEPTED';

        IF v_unaccepted = 0 THEN
            INSERT INTO reservation (request_id, customer_id, table_id, slot_id, guests, status)
            VALUES (CONCAT('group-', p_group_id), v_g_org, v_g_table, v_g_slot, v_g_guests, 'CONFIRMED');
            SET v_g_res = LAST_INSERT_ID();

            UPDATE table_allocation
            SET reservation_id = v_g_res, group_id = NULL
            WHERE group_id = p_group_id;

            UPDATE group_booking
            SET status = 'CONFIRMED', reservation_id = v_g_res
            WHERE id = p_group_id;

            INSERT INTO notification (user_id, type, message, link)
            SELECT user_id, 'GROUP_CONFIRMED', 'Everyone accepted! Your group booking is confirmed.', '/my-bookings.jsp'
            FROM group_member WHERE group_id = p_group_id;

            SET v_outcome = 'GROUP_CONFIRMED';
            SET v_payload = JSON_OBJECT(
                'code', 'GROUP_CONFIRMED',
                'group_id', p_group_id,
                'reservation_id', v_g_res,
                'guests', v_g_guests
            );
        ELSE
            SET v_outcome = 'REJECTED';
            SET v_payload = JSON_OBJECT('code', 'REJECTED', 'message', 'Waiting for all invited members to accept.');
        END IF;
    END IF;

    UPDATE command_result
    SET result_code = v_outcome, reservation_id = v_g_res, result_payload = v_payload
    WHERE request_id = p_request_id;

    COMMIT;
    SELECT v_payload AS result;
END$$


DROP PROCEDURE IF EXISTS group_cancel$$
CREATE PROCEDURE group_cancel(
    IN p_request_id VARCHAR(100),
    IN p_actor_id BIGINT,
    IN p_restaurant_id BIGINT,
    IN p_group_id BIGINT
)
proc: BEGIN
    DECLARE v_pre_rest BIGINT DEFAULT NULL;
    DECLARE v_pre_slot BIGINT DEFAULT NULL;
    DECLARE v_rs_lock BIGINT DEFAULT NULL;
    DECLARE v_locked_customer BIGINT DEFAULT NULL;
    DECLARE v_existing_customer BIGINT DEFAULT NULL;
    DECLARE v_existing_fingerprint CHAR(64);
    DECLARE v_existing_result VARCHAR(40);
    DECLARE v_existing_payload JSON;
    DECLARE v_fingerprint CHAR(64);
    DECLARE v_g_id BIGINT DEFAULT NULL;
    DECLARE v_g_rest BIGINT;
    DECLARE v_g_slot BIGINT;
    DECLARE v_g_org BIGINT;
    DECLARE v_g_table BIGINT;
    DECLARE v_g_guests INT;
    DECLARE v_g_status VARCHAR(20);
    DECLARE v_g_deadline DATETIME(6);
    DECLARE v_promoted_offer BIGINT DEFAULT NULL;
    DECLARE v_outcome VARCHAR(40) DEFAULT NULL;
    DECLARE v_payload JSON DEFAULT NULL;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    IF p_request_id IS NULL OR p_request_id = ''
       OR p_actor_id IS NULL OR p_actor_id <= 0
       OR p_restaurant_id IS NULL OR p_restaurant_id <= 0
       OR p_group_id IS NULL OR p_group_id <= 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Invalid group cancel parameters';
    END IF;

    SET v_fingerprint = SHA2(
        JSON_ARRAY('group_cancel', p_actor_id, p_restaurant_id, p_group_id),
        256
    );

    SELECT restaurant_id, slot_id INTO v_pre_rest, v_pre_slot
    FROM group_booking WHERE id = p_group_id;

    START TRANSACTION;

    IF v_pre_rest IS NOT NULL THEN
        SELECT restaurant_id INTO v_rs_lock
        FROM restaurant_slot
        WHERE restaurant_id = v_pre_rest AND slot_id = v_pre_slot
        FOR UPDATE;
    END IF;

    SELECT id, restaurant_id, slot_id, organizer_id, table_id, guests, status, deadline_at
    INTO v_g_id, v_g_rest, v_g_slot, v_g_org, v_g_table, v_g_guests, v_g_status, v_g_deadline
    FROM group_booking
    WHERE id = p_group_id
    FOR UPDATE;

    SELECT id INTO v_locked_customer
    FROM app_user
    WHERE id = p_actor_id AND role = 'CUSTOMER';

    IF v_locked_customer IS NULL THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Customer does not exist';
    END IF;

    INSERT INTO command_result (
        request_id, customer_id, operation, request_fingerprint, result_code
    )
    VALUES (
        p_request_id, p_actor_id, 'group_cancel', v_fingerprint, NULL
    )
    ON DUPLICATE KEY UPDATE id = LAST_INSERT_ID(id);

    SELECT customer_id, request_fingerprint, result_code, result_payload
    INTO v_existing_customer, v_existing_fingerprint, v_existing_result, v_existing_payload
    FROM command_result
    WHERE request_id = p_request_id
    FOR UPDATE;

    IF v_existing_customer <> p_actor_id OR v_existing_fingerprint <> v_fingerprint THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Request ID reused with different parameters';
    END IF;

    IF v_existing_result IS NOT NULL THEN
        COMMIT;
        SELECT v_existing_payload AS result;
        LEAVE proc;
    END IF;

    IF v_g_id IS NULL OR v_g_rest <> p_restaurant_id THEN
        SET v_outcome = 'GROUP_CLOSED';
        SET v_payload = JSON_OBJECT('code', 'GROUP_CLOSED');
    ELSEIF v_g_org <> p_actor_id THEN
        SET v_outcome = 'NOT_ORGANIZER';
        SET v_payload = JSON_OBJECT('code', 'NOT_ORGANIZER');
    ELSEIF v_g_status = 'PENDING' AND v_g_deadline <= NOW(6) THEN
        UPDATE group_booking SET status = 'EXPIRED' WHERE id = p_group_id;
        DELETE FROM table_allocation WHERE group_id = p_group_id;
        INSERT INTO notification (user_id, type, message, link)
        SELECT user_id, 'GROUP_EXPIRED', 'A group table hold expired before confirmation.', '/groups.jsp'
        FROM group_member WHERE group_id = p_group_id;
        CALL waitlist_promote_table(v_g_rest, v_g_slot, v_g_table, v_promoted_offer);
        SET v_outcome = 'GROUP_EXPIRED';
        SET v_payload = JSON_OBJECT('code', 'GROUP_EXPIRED');
    ELSEIF v_g_status = 'EXPIRED' THEN
        SET v_outcome = 'GROUP_EXPIRED';
        SET v_payload = JSON_OBJECT('code', 'GROUP_EXPIRED');
    ELSEIF v_g_status <> 'PENDING' THEN
        SET v_outcome = 'GROUP_CLOSED';
        SET v_payload = JSON_OBJECT('code', 'GROUP_CLOSED');
    ELSE
        UPDATE group_booking SET status = 'CANCELLED' WHERE id = p_group_id;
        DELETE FROM table_allocation WHERE group_id = p_group_id;
        INSERT INTO notification (user_id, type, message, link)
        SELECT user_id, 'GROUP_CANCELLED', 'The organizer cancelled the group table hold.', '/groups.jsp'
        FROM group_member WHERE group_id = p_group_id AND user_id <> p_actor_id;

        CALL waitlist_promote_table(v_g_rest, v_g_slot, v_g_table, v_promoted_offer);

        SET v_outcome = 'GROUP_CANCELLED';
        SET v_payload = JSON_OBJECT('code', 'GROUP_CANCELLED', 'group_id', p_group_id, 'guests', v_g_guests);
    END IF;

    UPDATE command_result
    SET result_code = v_outcome, result_payload = v_payload
    WHERE request_id = p_request_id;

    COMMIT;
    SELECT v_payload AS result;
END$$


DROP PROCEDURE IF EXISTS group_expire$$
CREATE PROCEDURE group_expire(
    IN p_group_id BIGINT,
    IN p_restaurant_id BIGINT
)
proc: BEGIN
    DECLARE v_pre_rest BIGINT DEFAULT NULL;
    DECLARE v_pre_slot BIGINT DEFAULT NULL;
    DECLARE v_rs_lock BIGINT DEFAULT NULL;
    DECLARE v_g_id BIGINT DEFAULT NULL;
    DECLARE v_g_slot BIGINT DEFAULT NULL;
    DECLARE v_g_table BIGINT DEFAULT NULL;
    DECLARE v_g_status VARCHAR(20) DEFAULT NULL;
    DECLARE v_g_deadline DATETIME(6) DEFAULT NULL;
    DECLARE v_promoted_offer BIGINT DEFAULT NULL;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    IF p_group_id IS NULL OR p_group_id <= 0
       OR p_restaurant_id IS NULL OR p_restaurant_id <= 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Invalid group expire parameters';
    END IF;

    SELECT restaurant_id, slot_id INTO v_pre_rest, v_pre_slot
    FROM group_booking WHERE id = p_group_id AND restaurant_id = p_restaurant_id;

    START TRANSACTION;

    IF v_pre_rest IS NOT NULL THEN
        SELECT restaurant_id INTO v_rs_lock
        FROM restaurant_slot
        WHERE restaurant_id = v_pre_rest AND slot_id = v_pre_slot
        FOR UPDATE;
    END IF;

    SELECT id, slot_id, table_id, status, deadline_at
    INTO v_g_id, v_g_slot, v_g_table, v_g_status, v_g_deadline
    FROM group_booking
    WHERE id = p_group_id AND restaurant_id = p_restaurant_id
    FOR UPDATE;

    IF v_g_id IS NULL THEN
        COMMIT;
        SELECT JSON_OBJECT('code', 'GROUP_CLOSED', 'group_id', p_group_id) AS result;
        LEAVE proc;
    END IF;

    IF v_g_status = 'PENDING' AND v_g_deadline <= NOW(6) THEN
        UPDATE group_booking SET status = 'EXPIRED' WHERE id = p_group_id;
        DELETE FROM table_allocation WHERE group_id = p_group_id;
        INSERT INTO notification (user_id, type, message, link)
        SELECT user_id, 'GROUP_EXPIRED', 'A group table hold expired before confirmation.', '/groups.jsp'
        FROM group_member WHERE group_id = p_group_id;
        CALL waitlist_promote_table(p_restaurant_id, v_g_slot, v_g_table, v_promoted_offer);
        COMMIT;
        SELECT JSON_OBJECT('code', 'EXPIRED', 'group_id', p_group_id) AS result;
    ELSE
        COMMIT;
        SELECT JSON_OBJECT('code', v_g_status, 'group_id', p_group_id) AS result;
    END IF;
END$$


DROP PROCEDURE IF EXISTS waitlist_join$$
CREATE PROCEDURE waitlist_join(
    IN p_request_id VARCHAR(100),
    IN p_actor_id BIGINT,
    IN p_restaurant_id BIGINT,
    IN p_slot_id BIGINT,
    IN p_guests INT
)
proc: BEGIN
    DECLARE v_slot_offered INT DEFAULT 0;
    DECLARE v_slot_start DATETIME DEFAULT NULL;
    DECLARE v_locked_customer BIGINT DEFAULT NULL;
    DECLARE v_existing_customer BIGINT DEFAULT NULL;
    DECLARE v_existing_fingerprint CHAR(64);
    DECLARE v_existing_result VARCHAR(40);
    DECLARE v_existing_payload JSON;
    DECLARE v_fingerprint CHAR(64);
    DECLARE v_max_capacity INT DEFAULT 0;
    DECLARE v_already_active INT DEFAULT 0;
    DECLARE v_member_conflict INT DEFAULT 0;
    DECLARE v_free_table BIGINT DEFAULT NULL;
    DECLARE v_entry_id BIGINT DEFAULT NULL;
    DECLARE v_entry_created DATETIME(6) DEFAULT NULL;
    DECLARE v_position INT DEFAULT 0;
    DECLARE v_outcome VARCHAR(40) DEFAULT NULL;
    DECLARE v_payload JSON DEFAULT NULL;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    IF p_request_id IS NULL OR p_request_id = ''
       OR p_actor_id IS NULL OR p_actor_id <= 0
       OR p_restaurant_id IS NULL OR p_restaurant_id <= 0
       OR p_slot_id IS NULL OR p_slot_id <= 0
       OR p_guests IS NULL OR p_guests <= 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Invalid waitlist join parameters';
    END IF;

    SET v_fingerprint = SHA2(
        JSON_ARRAY('waitlist_join', p_actor_id, p_restaurant_id, p_slot_id, p_guests),
        256
    );

    START TRANSACTION;

    -- Level 1: lock restaurant_slot
    SELECT COUNT(*) INTO v_slot_offered
    FROM restaurant_slot
    WHERE restaurant_id = p_restaurant_id AND slot_id = p_slot_id
    FOR UPDATE;

    -- Level 3: lock customer
    SELECT id INTO v_locked_customer
    FROM app_user
    WHERE id = p_actor_id AND role = 'CUSTOMER'
    FOR UPDATE;

    IF v_locked_customer IS NULL THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Customer does not exist';
    END IF;

    -- Level 4: command_result replay / mismatch check
    INSERT INTO command_result (
        request_id, customer_id, operation, request_fingerprint, result_code
    )
    VALUES (
        p_request_id, p_actor_id, 'waitlist_join', v_fingerprint, NULL
    )
    ON DUPLICATE KEY UPDATE id = LAST_INSERT_ID(id);

    SELECT customer_id, request_fingerprint, result_code, result_payload
    INTO v_existing_customer, v_existing_fingerprint, v_existing_result, v_existing_payload
    FROM command_result
    WHERE request_id = p_request_id
    FOR UPDATE;

    IF v_existing_customer <> p_actor_id OR v_existing_fingerprint <> v_fingerprint THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Request ID reused with different parameters';
    END IF;

    IF v_existing_result IS NOT NULL THEN
        COMMIT;
        SELECT v_existing_payload AS result;
        LEAVE proc;
    END IF;

    IF v_slot_offered > 0 THEN
        SELECT starts_at INTO v_slot_start FROM dining_slot WHERE id = p_slot_id;
    END IF;

    IF v_slot_offered = 0 OR v_slot_start IS NULL OR v_slot_start <= NOW() THEN
        SET v_outcome = 'SLOT_UNAVAILABLE';
        SET v_payload = JSON_OBJECT('code', 'SLOT_UNAVAILABLE');
    END IF;

    IF v_outcome IS NULL THEN
        SELECT COALESCE(MAX(capacity), 0) INTO v_max_capacity
        FROM dining_table
        WHERE restaurant_id = p_restaurant_id;

        IF v_max_capacity < p_guests THEN
            SET v_outcome = 'NO_COMPATIBLE_TABLE';
            SET v_payload = JSON_OBJECT('code', 'NO_COMPATIBLE_TABLE');
        END IF;
    END IF;

    IF v_outcome IS NULL THEN
        SELECT COUNT(*) INTO v_already_active
        FROM waitlist_entry
        WHERE customer_id = p_actor_id
          AND restaurant_id = p_restaurant_id
          AND slot_id = p_slot_id
          AND status IN ('WAITING', 'OFFERED');

        IF v_already_active > 0 THEN
            SET v_outcome = 'ALREADY_ON_WAITLIST';
            SET v_payload = JSON_OBJECT('code', 'ALREADY_ON_WAITLIST');
        END IF;
    END IF;

    IF v_outcome IS NULL THEN
        SELECT COUNT(*) INTO v_member_conflict
        FROM reservation
        WHERE customer_id = p_actor_id AND slot_id = p_slot_id AND status = 'CONFIRMED';

        IF v_member_conflict = 0 THEN
            SELECT COUNT(*) INTO v_member_conflict
            FROM group_member gm
            JOIN group_booking g ON g.id = gm.group_id
            WHERE gm.user_id = p_actor_id
              AND gm.response = 'ACCEPTED'
              AND g.slot_id = p_slot_id
              AND (g.status = 'CONFIRMED' OR (g.status = 'PENDING' AND g.deadline_at > NOW(6)));
        END IF;

        IF v_member_conflict = 0 THEN
            SELECT COUNT(*) INTO v_member_conflict
            FROM waitlist_offer wo
            WHERE wo.customer_id = p_actor_id
              AND wo.slot_id = p_slot_id
              AND wo.status = 'OFFERED'
              AND wo.deadline_at > NOW(6);
        END IF;

        IF v_member_conflict > 0 THEN
            SET v_outcome = 'MEMBER_SLOT_CONFLICT';
            SET v_payload = JSON_OBJECT('code', 'MEMBER_SLOT_CONFLICT');
        END IF;
    END IF;

    IF v_outcome IS NULL THEN
        SELECT t.id INTO v_free_table
        FROM dining_table t
        WHERE t.restaurant_id = p_restaurant_id
          AND t.capacity >= p_guests
          AND NOT EXISTS (
              SELECT 1 FROM table_allocation a
              WHERE a.table_id = t.id AND a.slot_id = p_slot_id
          )
        LIMIT 1;

        IF v_free_table IS NOT NULL THEN
            SET v_outcome = 'TABLE_AVAILABLE';
            SET v_payload = JSON_OBJECT('code', 'TABLE_AVAILABLE');
        END IF;
    END IF;

    IF v_outcome IS NOT NULL THEN
        UPDATE command_result
        SET result_code = v_outcome, result_payload = v_payload
        WHERE request_id = p_request_id;
        COMMIT;
        SELECT v_payload AS result;
        LEAVE proc;
    END IF;

    INSERT INTO waitlist_entry (
        request_id, restaurant_id, slot_id, customer_id, guests, status
    )
    VALUES (
        p_request_id, p_restaurant_id, p_slot_id, p_actor_id, p_guests, 'WAITING'
    );
    SET v_entry_id = LAST_INSERT_ID();

    SELECT created_at INTO v_entry_created FROM waitlist_entry WHERE id = v_entry_id;
    SELECT COUNT(*) INTO v_position
    FROM waitlist_entry
    WHERE restaurant_id = p_restaurant_id
      AND slot_id = p_slot_id
      AND status = 'WAITING'
      AND (created_at < v_entry_created OR (created_at = v_entry_created AND id <= v_entry_id));

    SET v_payload = JSON_OBJECT(
        'code', 'WAITLIST_JOINED',
        'entry_id', v_entry_id,
        'guests', p_guests,
        'position', v_position
    );

    UPDATE command_result
    SET result_code = 'WAITLIST_JOINED', result_payload = v_payload
    WHERE request_id = p_request_id;

    COMMIT;
    SELECT v_payload AS result;
END$$


DROP PROCEDURE IF EXISTS waitlist_leave$$
CREATE PROCEDURE waitlist_leave(
    IN p_request_id VARCHAR(100),
    IN p_actor_id BIGINT,
    IN p_restaurant_id BIGINT,
    IN p_entry_id BIGINT
)
proc: BEGIN
    DECLARE v_pre_rest BIGINT DEFAULT NULL;
    DECLARE v_pre_slot BIGINT DEFAULT NULL;
    DECLARE v_rs_lock BIGINT DEFAULT NULL;
    DECLARE v_locked_customer BIGINT DEFAULT NULL;
    DECLARE v_existing_customer BIGINT DEFAULT NULL;
    DECLARE v_existing_fingerprint CHAR(64);
    DECLARE v_existing_result VARCHAR(40);
    DECLARE v_existing_payload JSON;
    DECLARE v_fingerprint CHAR(64);
    DECLARE v_e_id BIGINT DEFAULT NULL;
    DECLARE v_e_rest BIGINT;
    DECLARE v_e_slot BIGINT;
    DECLARE v_e_cust BIGINT;
    DECLARE v_e_status VARCHAR(20);
    DECLARE v_o_id BIGINT DEFAULT NULL;
    DECLARE v_o_table BIGINT DEFAULT NULL;
    DECLARE v_o_status VARCHAR(20) DEFAULT NULL;
    DECLARE v_o_deadline DATETIME(6) DEFAULT NULL;
    DECLARE v_promoted_offer BIGINT DEFAULT NULL;
    DECLARE v_outcome VARCHAR(40) DEFAULT NULL;
    DECLARE v_payload JSON DEFAULT NULL;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    IF p_request_id IS NULL OR p_request_id = ''
       OR p_actor_id IS NULL OR p_actor_id <= 0
       OR p_restaurant_id IS NULL OR p_restaurant_id <= 0
       OR p_entry_id IS NULL OR p_entry_id <= 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Invalid waitlist leave parameters';
    END IF;

    SET v_fingerprint = SHA2(
        JSON_ARRAY('waitlist_leave', p_actor_id, p_restaurant_id, p_entry_id),
        256
    );

    SELECT restaurant_id, slot_id INTO v_pre_rest, v_pre_slot
    FROM waitlist_entry WHERE id = p_entry_id;

    START TRANSACTION;

    IF v_pre_rest IS NOT NULL THEN
        SELECT restaurant_id INTO v_rs_lock
        FROM restaurant_slot
        WHERE restaurant_id = v_pre_rest AND slot_id = v_pre_slot
        FOR UPDATE;
    END IF;

    SELECT id, restaurant_id, slot_id, customer_id, status
    INTO v_e_id, v_e_rest, v_e_slot, v_e_cust, v_e_status
    FROM waitlist_entry
    WHERE id = p_entry_id
    FOR UPDATE;

    SELECT id INTO v_locked_customer
    FROM app_user
    WHERE id = p_actor_id AND role = 'CUSTOMER';

    IF v_locked_customer IS NULL THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Customer does not exist';
    END IF;

    INSERT INTO command_result (
        request_id, customer_id, operation, request_fingerprint, result_code
    )
    VALUES (
        p_request_id, p_actor_id, 'waitlist_leave', v_fingerprint, NULL
    )
    ON DUPLICATE KEY UPDATE id = LAST_INSERT_ID(id);

    SELECT customer_id, request_fingerprint, result_code, result_payload
    INTO v_existing_customer, v_existing_fingerprint, v_existing_result, v_existing_payload
    FROM command_result
    WHERE request_id = p_request_id
    FOR UPDATE;

    IF v_existing_customer <> p_actor_id OR v_existing_fingerprint <> v_fingerprint THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Request ID reused with different parameters';
    END IF;

    IF v_existing_result IS NOT NULL THEN
        COMMIT;
        SELECT v_existing_payload AS result;
        LEAVE proc;
    END IF;

    IF v_e_id IS NULL OR v_e_rest <> p_restaurant_id OR v_e_cust <> p_actor_id THEN
        SET v_outcome = 'WAITLIST_NOT_FOUND';
        SET v_payload = JSON_OBJECT('code', 'WAITLIST_NOT_FOUND');
    ELSEIF v_e_status = 'WAITING' THEN
        UPDATE waitlist_entry SET status = 'CANCELLED' WHERE id = p_entry_id;
        SET v_outcome = 'WAITLIST_LEFT';
        SET v_payload = JSON_OBJECT('code', 'WAITLIST_LEFT', 'entry_id', p_entry_id);
    ELSEIF v_e_status = 'OFFERED' THEN
        SELECT id, table_id, status, deadline_at
        INTO v_o_id, v_o_table, v_o_status, v_o_deadline
        FROM waitlist_offer
        WHERE entry_id = p_entry_id
        FOR UPDATE;

        IF v_o_id IS NOT NULL AND v_o_status = 'OFFERED' AND v_o_deadline <= NOW(6) THEN
            UPDATE waitlist_offer SET status = 'EXPIRED' WHERE id = v_o_id;
            UPDATE waitlist_entry SET status = 'EXPIRED' WHERE id = p_entry_id;
            DELETE FROM table_allocation WHERE offer_id = v_o_id;
            INSERT INTO notification (user_id, type, message, link)
            VALUES (p_actor_id, 'WAITLIST_EXPIRED', 'Your waiting-list table offer expired.', '/my-bookings.jsp');
            CALL waitlist_promote_table(v_e_rest, v_e_slot, v_o_table, v_promoted_offer);
            SET v_outcome = 'WAITLIST_CLOSED';
            SET v_payload = JSON_OBJECT('code', 'WAITLIST_CLOSED');
        ELSE
            IF v_o_id IS NOT NULL AND v_o_status = 'OFFERED' THEN
                UPDATE waitlist_offer SET status = 'DECLINED', responded_at = NOW(6) WHERE id = v_o_id;
                DELETE FROM table_allocation WHERE offer_id = v_o_id;
            END IF;
            UPDATE waitlist_entry SET status = 'CANCELLED' WHERE id = p_entry_id;
            IF v_o_table IS NOT NULL THEN
                CALL waitlist_promote_table(v_e_rest, v_e_slot, v_o_table, v_promoted_offer);
            END IF;
            SET v_outcome = 'WAITLIST_LEFT';
            SET v_payload = JSON_OBJECT('code', 'WAITLIST_LEFT', 'entry_id', p_entry_id);
        END IF;
    ELSE
        SET v_outcome = 'WAITLIST_CLOSED';
        SET v_payload = JSON_OBJECT('code', 'WAITLIST_CLOSED');
    END IF;

    UPDATE command_result
    SET result_code = v_outcome, result_payload = v_payload
    WHERE request_id = p_request_id;

    COMMIT;
    SELECT v_payload AS result;
END$$


DROP PROCEDURE IF EXISTS waitlist_respond$$
CREATE PROCEDURE waitlist_respond(
    IN p_request_id VARCHAR(100),
    IN p_actor_id BIGINT,
    IN p_restaurant_id BIGINT,
    IN p_offer_id BIGINT,
    IN p_response VARCHAR(16)
)
proc: BEGIN
    DECLARE v_pre_rest BIGINT DEFAULT NULL;
    DECLARE v_pre_slot BIGINT DEFAULT NULL;
    DECLARE v_rs_lock BIGINT DEFAULT NULL;
    DECLARE v_locked_customer BIGINT DEFAULT NULL;
    DECLARE v_existing_customer BIGINT DEFAULT NULL;
    DECLARE v_existing_fingerprint CHAR(64);
    DECLARE v_existing_result VARCHAR(40);
    DECLARE v_existing_payload JSON;
    DECLARE v_fingerprint CHAR(64);
    DECLARE v_o_id BIGINT DEFAULT NULL;
    DECLARE v_o_entry BIGINT;
    DECLARE v_o_rest BIGINT;
    DECLARE v_o_slot BIGINT;
    DECLARE v_o_table BIGINT;
    DECLARE v_o_cust BIGINT;
    DECLARE v_o_guests INT;
    DECLARE v_o_status VARCHAR(20);
    DECLARE v_o_deadline DATETIME(6);
    DECLARE v_member_conflict INT DEFAULT 0;
    DECLARE v_reservation_id BIGINT DEFAULT NULL;
    DECLARE v_promoted_offer BIGINT DEFAULT NULL;
    DECLARE v_outcome VARCHAR(40) DEFAULT NULL;
    DECLARE v_payload JSON DEFAULT NULL;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    IF p_request_id IS NULL OR p_request_id = ''
       OR p_actor_id IS NULL OR p_actor_id <= 0
       OR p_restaurant_id IS NULL OR p_restaurant_id <= 0
       OR p_offer_id IS NULL OR p_offer_id <= 0
       OR p_response NOT IN ('accept', 'decline') THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Invalid waitlist response parameters';
    END IF;

    SET v_fingerprint = SHA2(
        JSON_ARRAY('waitlist_respond', p_actor_id, p_restaurant_id, p_offer_id, p_response),
        256
    );

    SELECT restaurant_id, slot_id INTO v_pre_rest, v_pre_slot
    FROM waitlist_offer WHERE id = p_offer_id;

    START TRANSACTION;

    -- Level 1: lock restaurant_slot
    IF v_pre_rest IS NOT NULL THEN
        SELECT restaurant_id INTO v_rs_lock
        FROM restaurant_slot
        WHERE restaurant_id = v_pre_rest AND slot_id = v_pre_slot
        FOR UPDATE;
    END IF;

    -- Level 2: lock waitlist_offer
    SELECT id, entry_id, restaurant_id, slot_id, table_id, customer_id, guests, status, deadline_at
    INTO v_o_id, v_o_entry, v_o_rest, v_o_slot, v_o_table, v_o_cust, v_o_guests, v_o_status, v_o_deadline
    FROM waitlist_offer
    WHERE id = p_offer_id
    FOR UPDATE;

    -- Level 3: lock customer FOR UPDATE only on accept
    IF p_response = 'accept' THEN
        SELECT id INTO v_locked_customer
        FROM app_user
        WHERE id = p_actor_id AND role = 'CUSTOMER'
        FOR UPDATE;
    ELSE
        SELECT id INTO v_locked_customer
        FROM app_user
        WHERE id = p_actor_id AND role = 'CUSTOMER';
    END IF;

    IF v_locked_customer IS NULL THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Customer does not exist';
    END IF;

    -- Level 4: command_result replay / mismatch check
    INSERT INTO command_result (
        request_id, customer_id, operation, request_fingerprint, result_code
    )
    VALUES (
        p_request_id, p_actor_id, 'waitlist_respond', v_fingerprint, NULL
    )
    ON DUPLICATE KEY UPDATE id = LAST_INSERT_ID(id);

    SELECT customer_id, request_fingerprint, result_code, result_payload
    INTO v_existing_customer, v_existing_fingerprint, v_existing_result, v_existing_payload
    FROM command_result
    WHERE request_id = p_request_id
    FOR UPDATE;

    IF v_existing_customer <> p_actor_id OR v_existing_fingerprint <> v_fingerprint THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Request ID reused with different parameters';
    END IF;

    IF v_existing_result IS NOT NULL THEN
        COMMIT;
        SELECT v_existing_payload AS result;
        LEAVE proc;
    END IF;

    IF v_o_id IS NULL OR v_o_rest <> p_restaurant_id OR v_o_cust <> p_actor_id THEN
        SET v_outcome = 'OFFER_NOT_FOUND';
        SET v_payload = JSON_OBJECT('code', 'OFFER_NOT_FOUND');
    ELSEIF v_o_status = 'OFFERED' AND v_o_deadline <= NOW(6) THEN
        UPDATE waitlist_offer SET status = 'EXPIRED' WHERE id = p_offer_id;
        UPDATE waitlist_entry SET status = 'EXPIRED' WHERE id = v_o_entry;
        DELETE FROM table_allocation WHERE offer_id = p_offer_id;
        INSERT INTO notification (user_id, type, message, link)
        VALUES (p_actor_id, 'WAITLIST_EXPIRED', 'Your waiting-list table offer expired.', '/my-bookings.jsp');
        CALL waitlist_promote_table(v_o_rest, v_o_slot, v_o_table, v_promoted_offer);
        SET v_outcome = 'OFFER_EXPIRED';
        SET v_payload = JSON_OBJECT('code', 'OFFER_EXPIRED');
    ELSEIF v_o_status = 'EXPIRED' THEN
        SET v_outcome = 'OFFER_EXPIRED';
        SET v_payload = JSON_OBJECT('code', 'OFFER_EXPIRED');
    ELSEIF v_o_status <> 'OFFERED' THEN
        SET v_outcome = 'OFFER_CLOSED';
        SET v_payload = JSON_OBJECT('code', 'OFFER_CLOSED');
    ELSEIF p_response = 'decline' THEN
        UPDATE waitlist_offer SET status = 'DECLINED', responded_at = NOW(6) WHERE id = p_offer_id;
        UPDATE waitlist_entry SET status = 'CANCELLED' WHERE id = v_o_entry;
        DELETE FROM table_allocation WHERE offer_id = p_offer_id;
        CALL waitlist_promote_table(v_o_rest, v_o_slot, v_o_table, v_promoted_offer);
        SET v_outcome = 'OFFER_DECLINED';
        SET v_payload = JSON_OBJECT('code', 'OFFER_DECLINED', 'offer_id', p_offer_id, 'entry_id', v_o_entry);
    ELSE
        -- Accept: verify no conflicting reservation, group, or other active offer for this slot
        SELECT COUNT(*) INTO v_member_conflict
        FROM reservation
        WHERE customer_id = p_actor_id AND slot_id = v_o_slot AND status = 'CONFIRMED';

        IF v_member_conflict = 0 THEN
            SELECT COUNT(*) INTO v_member_conflict
            FROM group_member gm
            JOIN group_booking g ON g.id = gm.group_id
            WHERE gm.user_id = p_actor_id
              AND gm.response = 'ACCEPTED'
              AND g.slot_id = v_o_slot
              AND (g.status = 'CONFIRMED' OR (g.status = 'PENDING' AND g.deadline_at > NOW(6)));
        END IF;

        IF v_member_conflict = 0 THEN
            SELECT COUNT(*) INTO v_member_conflict
            FROM waitlist_offer wo
            WHERE wo.customer_id = p_actor_id
              AND wo.id <> p_offer_id
              AND wo.slot_id = v_o_slot
              AND wo.status = 'OFFERED'
              AND wo.deadline_at > NOW(6);
        END IF;

        IF v_member_conflict > 0 THEN
            SET v_outcome = 'MEMBER_SLOT_CONFLICT';
            SET v_payload = JSON_OBJECT('code', 'MEMBER_SLOT_CONFLICT');
        ELSE
            INSERT INTO reservation (request_id, customer_id, table_id, slot_id, guests, status)
            VALUES (CONCAT('waitlist-offer-', p_offer_id), p_actor_id, v_o_table, v_o_slot, v_o_guests, 'CONFIRMED');
            SET v_reservation_id = LAST_INSERT_ID();

            -- Atomically convert exclusive offer hold to confirmed reservation allocation (no unallocated gap)
            UPDATE table_allocation
            SET reservation_id = v_reservation_id, offer_id = NULL
            WHERE offer_id = p_offer_id;

            UPDATE waitlist_offer
            SET status = 'ACCEPTED', reservation_id = v_reservation_id, responded_at = NOW(6)
            WHERE id = p_offer_id;

            UPDATE waitlist_entry
            SET status = 'ACCEPTED'
            WHERE id = v_o_entry;

            INSERT INTO notification (user_id, type, message, link)
            VALUES (p_actor_id, 'WAITLIST_ACCEPTED', 'Your waiting-list offer is now a confirmed booking!', '/my-bookings.jsp');

            SET v_outcome = 'OFFER_ACCEPTED';
            SET v_payload = JSON_OBJECT(
                'code', 'OFFER_ACCEPTED',
                'offer_id', p_offer_id,
                'entry_id', v_o_entry,
                'reservation_id', v_reservation_id,
                'table_id', v_o_table
            );
        END IF;
    END IF;

    UPDATE command_result
    SET result_code = v_outcome, reservation_id = v_reservation_id, result_payload = v_payload
    WHERE request_id = p_request_id;

    COMMIT;
    SELECT v_payload AS result;
END$$


DROP PROCEDURE IF EXISTS waitlist_expire$$
CREATE PROCEDURE waitlist_expire(
    IN p_offer_id BIGINT,
    IN p_restaurant_id BIGINT
)
proc: BEGIN
    DECLARE v_pre_rest BIGINT DEFAULT NULL;
    DECLARE v_pre_slot BIGINT DEFAULT NULL;
    DECLARE v_rs_lock BIGINT DEFAULT NULL;
    DECLARE v_o_id BIGINT DEFAULT NULL;
    DECLARE v_o_entry BIGINT DEFAULT NULL;
    DECLARE v_o_slot BIGINT DEFAULT NULL;
    DECLARE v_o_table BIGINT DEFAULT NULL;
    DECLARE v_o_cust BIGINT DEFAULT NULL;
    DECLARE v_o_status VARCHAR(20) DEFAULT NULL;
    DECLARE v_o_deadline DATETIME(6) DEFAULT NULL;
    DECLARE v_promoted_offer BIGINT DEFAULT NULL;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    IF p_offer_id IS NULL OR p_offer_id <= 0
       OR p_restaurant_id IS NULL OR p_restaurant_id <= 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Invalid waitlist expire parameters';
    END IF;

    SELECT restaurant_id, slot_id INTO v_pre_rest, v_pre_slot
    FROM waitlist_offer WHERE id = p_offer_id AND restaurant_id = p_restaurant_id;

    START TRANSACTION;

    IF v_pre_rest IS NOT NULL THEN
        SELECT restaurant_id INTO v_rs_lock
        FROM restaurant_slot
        WHERE restaurant_id = v_pre_rest AND slot_id = v_pre_slot
        FOR UPDATE;
    END IF;

    SELECT id, entry_id, slot_id, table_id, customer_id, status, deadline_at
    INTO v_o_id, v_o_entry, v_o_slot, v_o_table, v_o_cust, v_o_status, v_o_deadline
    FROM waitlist_offer
    WHERE id = p_offer_id AND restaurant_id = p_restaurant_id
    FOR UPDATE;

    IF v_o_id IS NULL THEN
        COMMIT;
        SELECT JSON_OBJECT('code', 'OFFER_CLOSED', 'offer_id', p_offer_id, 'promoted_offer_id', NULL) AS result;
        LEAVE proc;
    END IF;

    IF v_o_status = 'OFFERED' AND v_o_deadline <= NOW(6) THEN
        UPDATE waitlist_offer SET status = 'EXPIRED' WHERE id = p_offer_id;
        UPDATE waitlist_entry SET status = 'EXPIRED' WHERE id = v_o_entry;
        DELETE FROM table_allocation WHERE offer_id = p_offer_id;
        INSERT INTO notification (user_id, type, message, link)
        VALUES (v_o_cust, 'WAITLIST_EXPIRED', 'Your waiting-list table offer expired.', '/my-bookings.jsp');
        CALL waitlist_promote_table(p_restaurant_id, v_o_slot, v_o_table, v_promoted_offer);
        COMMIT;
        SELECT JSON_OBJECT('code', 'EXPIRED', 'offer_id', p_offer_id, 'promoted_offer_id', v_promoted_offer) AS result;
    ELSE
        COMMIT;
        SELECT JSON_OBJECT('code', v_o_status, 'offer_id', p_offer_id, 'promoted_offer_id', NULL) AS result;
    END IF;
END$$

DELIMITER ;
