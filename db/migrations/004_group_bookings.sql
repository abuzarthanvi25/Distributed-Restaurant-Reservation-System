-- Migration 004: group bookings, member invitations/responses, notifications,
-- and table_allocation support for temporary group holds.
--
-- Run ONCE on an existing database (fresh volumes already get all of this from
-- gatherseat_schema.sql and booking_commands.sql). Run as MySQL root because
-- replacing stored procedures created by root requires SYSTEM_USER privilege:
--   docker compose exec -T mysql sh -c 'mysql -u root -p"$MYSQL_ROOT_PASSWORD" gatherseat' < db/migrations/004_group_bookings.sql
--
-- Preserves all existing reservation and table_allocation rows.

CREATE TABLE IF NOT EXISTS group_booking (
    id BIGINT PRIMARY KEY AUTO_INCREMENT,
    request_id VARCHAR(100) NOT NULL UNIQUE,
    restaurant_id BIGINT NOT NULL,
    slot_id BIGINT NOT NULL,
    organizer_id BIGINT NOT NULL,
    table_id BIGINT NOT NULL,
    guests INT NOT NULL,
    status ENUM('PENDING', 'CONFIRMED', 'CANCELLED', 'EXPIRED') NOT NULL DEFAULT 'PENDING',
    deadline_at DATETIME(6) NOT NULL,
    reservation_id BIGINT NULL UNIQUE,
    created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    FOREIGN KEY (restaurant_id, slot_id) REFERENCES restaurant_slot(restaurant_id, slot_id),
    FOREIGN KEY (organizer_id) REFERENCES app_user(id),
    FOREIGN KEY (table_id) REFERENCES dining_table(id),
    FOREIGN KEY (reservation_id) REFERENCES reservation(id),
    INDEX idx_group_restaurant_status (restaurant_id, status),
    CHECK (guests > 0)
);

CREATE TABLE IF NOT EXISTS group_member (
    group_id BIGINT NOT NULL,
    user_id BIGINT NOT NULL,
    response ENUM('INVITED', 'ACCEPTED', 'DECLINED') NOT NULL DEFAULT 'INVITED',
    responded_at DATETIME(6) NULL,
    PRIMARY KEY (group_id, user_id),
    FOREIGN KEY (group_id) REFERENCES group_booking(id),
    FOREIGN KEY (user_id) REFERENCES app_user(id),
    INDEX idx_group_member_user_resp (user_id, response)
);

CREATE TABLE IF NOT EXISTS notification (
    id BIGINT PRIMARY KEY AUTO_INCREMENT,
    user_id BIGINT NOT NULL,
    type VARCHAR(50) NOT NULL,
    message VARCHAR(255) NOT NULL,
    link VARCHAR(255) NULL,
    created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    read_at DATETIME NULL,
    FOREIGN KEY (user_id) REFERENCES app_user(id),
    INDEX idx_notification_user_read (user_id, read_at, id)
);

ALTER TABLE table_allocation
    DROP PRIMARY KEY,
    ADD COLUMN id BIGINT PRIMARY KEY AUTO_INCREMENT FIRST,
    MODIFY COLUMN reservation_id BIGINT NULL,
    ADD COLUMN group_id BIGINT NULL AFTER reservation_id,
    ADD UNIQUE KEY uq_alloc_reservation (reservation_id),
    ADD UNIQUE KEY uq_alloc_group (group_id),
    ADD CONSTRAINT fk_alloc_group FOREIGN KEY (group_id) REFERENCES group_booking(id),
    ADD CONSTRAINT chk_alloc_owner CHECK (
        (reservation_id IS NOT NULL AND group_id IS NULL)
        OR (reservation_id IS NULL AND group_id IS NOT NULL)
    );

-- Optional extra customer for 3-member group demos
INSERT IGNORE INTO app_user (id, name, email, password_hash, role) VALUES
(4, 'Customer Three', 'customer3@gatherseat.test', '$2a$12$o3P1qRsneeGnUX/qi20H6.KiCG8HfvbA1YnZPOPMFCP7r1E1SAiUK', 'CUSTOMER');

DELIMITER $$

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

    SELECT id INTO v_locked_customer
    FROM app_user
    WHERE id = p_customer_id AND role = 'CUSTOMER'
    FOR UPDATE;

    IF v_locked_customer IS NULL THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Customer does not exist';
    END IF;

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

    SELECT COUNT(*) INTO v_slot_offered
    FROM restaurant_slot
    WHERE restaurant_id = p_restaurant_id
      AND slot_id = p_slot_id
    FOR UPDATE;

    IF v_slot_offered > 0 THEN
        SELECT starts_at INTO v_slot_start
        FROM dining_slot
        WHERE id = p_slot_id;
    END IF;

    IF v_slot_offered = 0 OR v_slot_start IS NULL OR v_slot_start <= NOW() THEN
        SET v_outcome = 'SLOT_UNAVAILABLE';
    END IF;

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

        IF v_member_conflict > 0 THEN
            SET v_outcome = 'MEMBER_SLOT_CONFLICT';
        END IF;
    END IF;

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
    DECLARE v_status VARCHAR(20) DEFAULT NULL;
    DECLARE v_reservation BIGINT DEFAULT NULL;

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

    START TRANSACTION;

    SELECT id, status
    INTO v_reservation, v_status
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

    SELECT id INTO v_locked_customer
    FROM app_user
    WHERE id = p_actor_id AND role = 'CUSTOMER'
    FOR UPDATE;

    IF v_locked_customer IS NULL THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Customer does not exist';
    END IF;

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

    SELECT COUNT(*) INTO v_slot_offered
    FROM restaurant_slot
    WHERE restaurant_id = p_restaurant_id AND slot_id = p_slot_id
    FOR UPDATE;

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

    START TRANSACTION;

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

    -- Lock group_booking before app_user to match group_expire and avoid deadlocks
    SELECT id, restaurant_id, slot_id, organizer_id, table_id, guests, status, deadline_at
    INTO v_g_id, v_g_rest, v_g_slot, v_g_org, v_g_table, v_g_guests, v_g_status, v_g_deadline
    FROM group_booking
    WHERE id = p_group_id
    FOR UPDATE;

    SELECT id INTO v_locked_customer
    FROM app_user
    WHERE id = p_actor_id AND role = 'CUSTOMER'
    FOR UPDATE;

    IF v_locked_customer IS NULL THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Customer does not exist';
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

    START TRANSACTION;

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

    -- Lock group_booking before app_user to match group_expire and avoid deadlocks
    SELECT id, restaurant_id, slot_id, organizer_id, table_id, guests, status, deadline_at, reservation_id
    INTO v_g_id, v_g_rest, v_g_slot, v_g_org, v_g_table, v_g_guests, v_g_status, v_g_deadline, v_g_res
    FROM group_booking
    WHERE id = p_group_id
    FOR UPDATE;

    SELECT id INTO v_locked_customer
    FROM app_user
    WHERE id = p_actor_id AND role = 'CUSTOMER'
    FOR UPDATE;

    IF v_locked_customer IS NULL THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Customer does not exist';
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
    DECLARE v_locked_customer BIGINT DEFAULT NULL;
    DECLARE v_existing_customer BIGINT DEFAULT NULL;
    DECLARE v_existing_fingerprint CHAR(64);
    DECLARE v_existing_result VARCHAR(40);
    DECLARE v_existing_payload JSON;
    DECLARE v_fingerprint CHAR(64);
    DECLARE v_g_id BIGINT DEFAULT NULL;
    DECLARE v_g_rest BIGINT;
    DECLARE v_g_org BIGINT;
    DECLARE v_g_guests INT;
    DECLARE v_g_status VARCHAR(20);
    DECLARE v_g_deadline DATETIME(6);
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

    START TRANSACTION;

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

    -- Lock group_booking before app_user to match group_expire and avoid deadlocks
    SELECT id, restaurant_id, organizer_id, guests, status, deadline_at
    INTO v_g_id, v_g_rest, v_g_org, v_g_guests, v_g_status, v_g_deadline
    FROM group_booking
    WHERE id = p_group_id
    FOR UPDATE;

    SELECT id INTO v_locked_customer
    FROM app_user
    WHERE id = p_actor_id AND role = 'CUSTOMER'
    FOR UPDATE;

    IF v_locked_customer IS NULL THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Customer does not exist';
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
    DECLARE v_g_id BIGINT DEFAULT NULL;
    DECLARE v_g_status VARCHAR(20) DEFAULT NULL;
    DECLARE v_g_deadline DATETIME(6) DEFAULT NULL;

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

    START TRANSACTION;

    SELECT id, status, deadline_at
    INTO v_g_id, v_g_status, v_g_deadline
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
        COMMIT;
        SELECT JSON_OBJECT('code', 'EXPIRED', 'group_id', p_group_id) AS result;
    ELSE
        COMMIT;
        SELECT JSON_OBJECT('code', v_g_status, 'group_id', p_group_id) AS result;
    END IF;
END$$

DELIMITER ;
