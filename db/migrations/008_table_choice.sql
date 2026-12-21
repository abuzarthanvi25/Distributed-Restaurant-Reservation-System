-- 008: let a booking or a group hold name the table it wants.
--
-- New procedures book_table_at and group_create_at take one more argument, p_table_id:
--   * NULL: exactly the old behaviour (smallest free table that fits), with the same request fingerprint, so
--     results stored before this migration still answer retried requests.
--   * a table id: that table is used if it belongs to the restaurant, seats the party and is free in the slot.
--     Otherwise the answer is TABLE_UNSUITABLE (not this restaurant's, or too small) or TABLE_TAKEN (someone has
--     it). Like every other refusal these are results, not errors.
-- book_table and group_create keep their old signatures and simply call the new procedures with NULL, so every
-- existing caller (tests, scripts) behaves as before. The Erlang worker calls the new procedures.
--
-- Re-runnable. Needs MySQL root or a user with CREATE ROUTINE (same as migrations 004 to 006).

DELIMITER $$

DROP PROCEDURE IF EXISTS book_table_at$$
CREATE PROCEDURE book_table_at(
    IN p_request_id VARCHAR(100),
    IN p_customer_id BIGINT,
    IN p_restaurant_id BIGINT,
    IN p_slot_id BIGINT,
    IN p_guests INT,
    IN p_table_id BIGINT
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

    -- Without a chosen table the fingerprint is exactly the one book_table always used, so stored results and
    -- retried requests from before this migration still match.
    IF p_table_id IS NULL THEN
        SET v_fingerprint = SHA2(
            JSON_ARRAY(p_customer_id, p_restaurant_id, p_slot_id, p_guests),
            256
        );
    ELSE
        SET v_fingerprint = SHA2(
            JSON_ARRAY(p_customer_id, p_restaurant_id, p_slot_id, p_guests, 'table', p_table_id),
            256
        );
    END IF;

    IF p_request_id IS NULL OR p_request_id = ''
       OR p_customer_id IS NULL
       OR p_restaurant_id IS NULL
       OR p_slot_id IS NULL
       OR p_guests IS NULL OR p_guests <= 0
       OR (p_table_id IS NOT NULL AND p_table_id <= 0) THEN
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

    -- The table the customer chose: it must belong to the restaurant, seat the party and be free. The
    -- restaurant_slot row locked above serialises every booking of this slot, so the check cannot race.
    IF v_outcome IS NULL AND p_table_id IS NOT NULL THEN
        SELECT t.id INTO v_table_id
        FROM dining_table t
        WHERE t.id = p_table_id
          AND t.restaurant_id = p_restaurant_id
          AND t.capacity >= p_guests;

        IF v_table_id IS NULL THEN
            SET v_outcome = 'TABLE_UNSUITABLE';
        ELSEIF EXISTS (
            SELECT 1 FROM table_allocation a
            WHERE a.table_id = v_table_id AND a.slot_id = p_slot_id
        ) THEN
            SET v_table_id = NULL;
            SET v_outcome = 'TABLE_TAKEN';
        END IF;
    END IF;

    -- no table chosen: smallest free table that fits (ties: lowest id), as before
    IF v_outcome IS NULL AND p_table_id IS NULL THEN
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

DROP PROCEDURE IF EXISTS book_table$$
CREATE PROCEDURE book_table(
    IN p_request_id VARCHAR(100),
    IN p_customer_id BIGINT,
    IN p_restaurant_id BIGINT,
    IN p_slot_id BIGINT,
    IN p_guests INT
)
BEGIN
    CALL book_table_at(p_request_id, p_customer_id, p_restaurant_id, p_slot_id, p_guests, NULL);
END$$

DROP PROCEDURE IF EXISTS group_create_at$$
CREATE PROCEDURE group_create_at(
    IN p_request_id VARCHAR(100),
    IN p_actor_id BIGINT,
    IN p_restaurant_id BIGINT,
    IN p_slot_id BIGINT,
    IN p_invitees_json JSON,
    IN p_table_id BIGINT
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
       OR p_invitees_json IS NULL OR JSON_TYPE(p_invitees_json) <> 'ARRAY'
       OR (p_table_id IS NOT NULL AND p_table_id <= 0) THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Invalid group creation parameters';
    END IF;

    SET v_invite_count = JSON_LENGTH(p_invitees_json);
    IF v_invite_count < 1 OR v_invite_count > 19 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Invalid number of invitees';
    END IF;

    -- Unchanged fingerprint when no table is chosen (see book_table_at).
    IF p_table_id IS NULL THEN
        SET v_fingerprint = SHA2(
            JSON_ARRAY('group_create', p_actor_id, p_restaurant_id, p_slot_id, p_invitees_json),
            256
        );
    ELSE
        SET v_fingerprint = SHA2(
            JSON_ARRAY('group_create', p_actor_id, p_restaurant_id, p_slot_id, p_invitees_json, 'table', p_table_id),
            256
        );
    END IF;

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

    -- The table the organizer chose (same rules as book_table_at).
    IF v_outcome IS NULL AND p_table_id IS NOT NULL THEN
        SELECT t.id INTO v_table_id
        FROM dining_table t
        WHERE t.id = p_table_id
          AND t.restaurant_id = p_restaurant_id
          AND t.capacity >= v_guests;

        IF v_table_id IS NULL THEN
            SET v_outcome = 'TABLE_UNSUITABLE';
            SET v_payload = JSON_OBJECT('code', 'TABLE_UNSUITABLE');
        ELSEIF EXISTS (
            SELECT 1 FROM table_allocation a
            WHERE a.table_id = v_table_id AND a.slot_id = p_slot_id
        ) THEN
            SET v_table_id = NULL;
            SET v_outcome = 'TABLE_TAKEN';
            SET v_payload = JSON_OBJECT('code', 'TABLE_TAKEN');
        END IF;
    END IF;

    -- no table chosen: smallest free table that fits, as before
    IF v_outcome IS NULL AND p_table_id IS NULL THEN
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

DROP PROCEDURE IF EXISTS group_create$$
CREATE PROCEDURE group_create(
    IN p_request_id VARCHAR(100),
    IN p_actor_id BIGINT,
    IN p_restaurant_id BIGINT,
    IN p_slot_id BIGINT,
    IN p_invitees_json JSON
)
BEGIN
    CALL group_create_at(p_request_id, p_actor_id, p_restaurant_id, p_slot_id, p_invitees_json, NULL);
END$$

DELIMITER ;
