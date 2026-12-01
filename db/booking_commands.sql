
DELIMITER $$

-- ---- notification helpers (used by the booking and group procedures) ----

DROP FUNCTION IF EXISTS describe_slot$$

-- "GatherSeat Pisa on Sat 5 Dec at 19:00", for notification texts.
CREATE FUNCTION describe_slot(p_restaurant_id BIGINT, p_slot_id BIGINT)
RETURNS VARCHAR(200)
READS SQL DATA
BEGIN
    DECLARE v_text VARCHAR(200) DEFAULT NULL;

    SELECT CONCAT(r.name, ' on ', DATE_FORMAT(s.starts_at, '%a %e %b'),
                  ' at ', DATE_FORMAT(s.starts_at, '%H:%i'))
    INTO v_text
    FROM restaurant r, dining_slot s
    WHERE r.id = p_restaurant_id AND s.id = p_slot_id;

    RETURN COALESCE(v_text, 'your table');
END$$

DROP FUNCTION IF EXISTS describe_reservation$$

CREATE FUNCTION describe_reservation(p_reservation_id BIGINT)
RETURNS VARCHAR(200)
READS SQL DATA
BEGIN
    DECLARE v_restaurant BIGINT DEFAULT NULL;
    DECLARE v_slot BIGINT DEFAULT NULL;

    SELECT t.restaurant_id, r.slot_id INTO v_restaurant, v_slot
    FROM reservation r
    JOIN dining_table t ON t.id = r.table_id
    WHERE r.id = p_reservation_id;

    RETURN describe_slot(v_restaurant, v_slot);
END$$

DROP PROCEDURE IF EXISTS notify_user$$

CREATE PROCEDURE notify_user(
    IN p_user_id BIGINT,
    IN p_type VARCHAR(40),
    IN p_message VARCHAR(300),
    IN p_link VARCHAR(255)
)
BEGIN
    INSERT INTO notification (user_id, type, message, link)
    VALUES (p_user_id, p_type, p_message, p_link);
END$$

DROP PROCEDURE IF EXISTS notify_group$$

-- Tells every member of a group who has not declined, except p_exclude_user (0 excludes nobody).
CREATE PROCEDURE notify_group(
    IN p_group_id BIGINT,
    IN p_exclude_user BIGINT,
    IN p_type VARCHAR(40),
    IN p_message VARCHAR(300)
)
BEGIN
    INSERT INTO notification (user_id, type, message, link)
    SELECT m.user_id, p_type, p_message, CONCAT('/group.jsp?id=', p_group_id)
    FROM group_member m
    WHERE m.group_id = p_group_id
      AND m.user_id <> p_exclude_user
      AND m.response <> 'DECLINED';
END$$

DROP PROCEDURE IF EXISTS book_table$$

-- Books the smallest free table that fits, for one customer, one restaurant and one slot.
--
-- Result: one row with a JSON column `result`.
--   {"code":"CONFIRMED","reservation_id":N,"table_id":N}   booked (a replay of the same request returns the stored result)
--   {"code":"NO_TABLE"}                                    no free table that fits
--   {"code":"MEMBER_SLOT_CONFLICT"}                        the customer already has an active booking in that slot
--   {"code":"SLOT_UNAVAILABLE"}                            the restaurant does not offer the slot, or it already started
-- Business refusals are results, not errors, and leave no trace (the transaction is rolled back).
-- Invalid parameters and a reused request id signal SQLSTATE 45000.
--
-- Lock order (always the same, so concurrent bookings cannot deadlock each other):
--   1. the customer row (serialises one member's bookings, which is what makes the member rule safe)
--   2. the command_result row of the request
--   3. the restaurant_slot row (serialises bookings for one restaurant and slot)
-- Backstops in the schema: uq_table_slot (a table is allocated once per slot) and
-- uq_member_slot_active (a member has one CONFIRMED reservation per slot).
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

    -- 1. lock the customer
    SELECT id INTO v_locked_customer
    FROM app_user
    WHERE id = p_customer_id AND role = 'CUSTOMER'
    FOR UPDATE;

    IF v_locked_customer IS NULL THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Customer does not exist';
    END IF;

    -- 2. register the request (or find the earlier one) and lock it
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

    -- a repeated request returns what it returned the first time
    IF v_existing_result IS NOT NULL THEN
        COMMIT;
        SELECT v_existing_payload AS result;
        LEAVE proc;
    END IF;

    -- 3. lock the restaurant slot, then check it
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

    -- one active booking per member and slot, across all restaurants
    IF v_outcome IS NULL THEN
        -- counts CONFIRMED reservations and seats accepted in live groups (see group_commands.sql)
        SET v_member_conflict = member_slot_busy(p_customer_id, p_slot_id, NULL);

        IF v_member_conflict > 0 THEN
            SET v_outcome = 'MEMBER_SLOT_CONFLICT';
        END IF;
    END IF;

    -- the smallest free table that fits (ties: lowest id)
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

    CALL notify_user(p_customer_id, 'BOOKING_CONFIRMED',
        CONCAT('Booking confirmed: ', describe_slot(p_restaurant_id, p_slot_id), ' for ', p_guests,
               IF(p_guests = 1, ' guest.', ' guests.')),
        '/my-bookings.jsp');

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

DELIMITER ;


DELIMITER $$

DROP PROCEDURE IF EXISTS cancel_booking$$

CREATE PROCEDURE cancel_booking(
    IN p_reservation_id BIGINT,
    IN p_customer_id BIGINT
)
BEGIN
    DECLARE v_status VARCHAR(20) DEFAULT NULL;
    DECLARE v_reservation BIGINT DEFAULT NULL;
    DECLARE v_group BIGINT DEFAULT NULL;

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

        DELETE FROM table_allocation
        WHERE reservation_id = p_reservation_id;

        -- cancelling a group's reservation cancels the group, which frees its members
        UPDATE group_booking
        SET status = 'CANCELLED'
        WHERE reservation_id = p_reservation_id;

        CALL notify_user(p_customer_id, 'BOOKING_CANCELLED',
            CONCAT('Booking cancelled: ', describe_reservation(p_reservation_id), '.'),
            '/my-bookings.jsp');

        SELECT id INTO v_group FROM group_booking WHERE reservation_id = p_reservation_id;
        IF v_group IS NOT NULL THEN
            CALL notify_group(v_group, p_customer_id, 'GROUP_CANCELLED',
                CONCAT('The organizer cancelled the group booking: ', describe_reservation(p_reservation_id), '.'));
        END IF;

        COMMIT;
        SELECT 'CANCELLED' AS result;
    END IF;
END$$

DELIMITER ;
