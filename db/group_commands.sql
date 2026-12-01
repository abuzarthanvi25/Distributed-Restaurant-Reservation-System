-- Group bookings. Loaded after booking_commands.sql (see compose.yaml and db/migrations/004_group_booking.sql).
--
-- A group is created by an organizer, who invites registered customers. Creating it holds the smallest free
-- table that fits the invited headcount. Members accept or decline, the organizer confirms (the hold becomes one
-- reservation owned by the organizer, sized to the accepted headcount) or cancels, and a hold nobody confirmed
-- expires at its deadline. Membership is fixed for the life of the group.
--
-- Results follow book_table: one row with a JSON column `result`. Business refusals are results and leave no
-- trace. Invalid parameters signal SQLSTATE 45000.
--
-- Lock order (always the same, so concurrent commands cannot deadlock each other):
--   1. the acting user's row in app_user
--   2. the command_result row of the request (create_group, confirm_group)
--   3. the group_booking row (or the restaurant_slot row when a table is picked)
-- confirm_group and expire_group both decide under the group row lock, so a confirmation racing with expiry has
-- exactly one outcome.

DELIMITER $$

DROP FUNCTION IF EXISTS member_slot_busy$$

-- True when the user already has a CONFIRMED reservation in the slot, or an accepted seat in a group that is
-- CONFIRMED or still PENDING before its deadline. p_exclude_group skips one group (the one being decided).
-- Callers hold the user's app_user row lock, which is what makes check-then-insert safe.
CREATE FUNCTION member_slot_busy(
    p_user_id BIGINT,
    p_slot_id BIGINT,
    p_exclude_group BIGINT
) RETURNS TINYINT(1)
READS SQL DATA
BEGIN
    DECLARE v_count INT DEFAULT 0;

    SELECT COUNT(*) INTO v_count
    FROM reservation
    WHERE customer_id = p_user_id
      AND slot_id = p_slot_id
      AND status = 'CONFIRMED';

    IF v_count = 0 THEN
        SELECT COUNT(*) INTO v_count
        FROM group_member m
        JOIN group_booking g ON g.id = m.group_id
        WHERE m.user_id = p_user_id
          AND m.response = 'ACCEPTED'
          AND g.slot_id = p_slot_id
          AND (p_exclude_group IS NULL OR g.id <> p_exclude_group)
          AND (g.status = 'CONFIRMED'
               OR (g.status = 'PENDING' AND g.deadline_at > NOW()));
    END IF;

    RETURN v_count > 0;
END$$

DROP PROCEDURE IF EXISTS create_group$$

--   {"code":"GROUP_CREATED","group_id":N,"table_id":N,"deadline_at":"..."}
--   {"code":"UNKNOWN_INVITEE"}         an email does not belong to a registered customer
--   {"code":"SLOT_UNAVAILABLE"}        the restaurant does not offer the slot, or it already started
--   {"code":"MEMBER_SLOT_CONFLICT"}    the organizer already has a booking or group seat in that slot
--   {"code":"NO_TABLE"}                no free table fits the headcount (invitees + organizer)
-- p_invitee_emails is a JSON array of normalised (trimmed, lower-case, sorted) emails.
CREATE PROCEDURE create_group(
    IN p_request_id VARCHAR(100),
    IN p_organizer_id BIGINT,
    IN p_restaurant_id BIGINT,
    IN p_slot_id BIGINT,
    IN p_invitee_emails JSON
)
proc: BEGIN
    DECLARE c_hold_minutes INT DEFAULT 15;
    DECLARE v_locked_organizer BIGINT DEFAULT NULL;
    DECLARE v_organizer_email VARCHAR(255);
    DECLARE v_organizer_name VARCHAR(100);
    DECLARE v_existing_customer BIGINT DEFAULT NULL;
    DECLARE v_existing_fingerprint CHAR(64);
    DECLARE v_existing_result VARCHAR(40);
    DECLARE v_existing_payload JSON;
    DECLARE v_fingerprint CHAR(64);
    DECLARE v_invitees INT DEFAULT 0;
    DECLARE v_distinct INT DEFAULT 0;
    DECLARE v_found INT DEFAULT 0;
    DECLARE v_self INT DEFAULT 0;
    DECLARE v_slot_offered INT DEFAULT 0;
    DECLARE v_slot_start DATETIME DEFAULT NULL;
    DECLARE v_table_id BIGINT DEFAULT NULL;
    DECLARE v_group_id BIGINT DEFAULT NULL;
    DECLARE v_deadline DATETIME;
    DECLARE v_outcome VARCHAR(40) DEFAULT NULL;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    IF p_request_id IS NULL OR p_request_id = ''
       OR p_organizer_id IS NULL
       OR p_restaurant_id IS NULL
       OR p_slot_id IS NULL
       OR p_invitee_emails IS NULL
       OR JSON_TYPE(p_invitee_emails) <> 'ARRAY'
       OR JSON_LENGTH(p_invitee_emails) < 1 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Invalid group parameters';
    END IF;

    SET v_invitees = JSON_LENGTH(p_invitee_emails);

    SELECT COUNT(DISTINCT jt.email) INTO v_distinct
    FROM JSON_TABLE(p_invitee_emails, '$[*]' COLUMNS (email VARCHAR(255) CHARACTER SET utf8mb4 COLLATE utf8mb4_0900_ai_ci PATH '$')) AS jt;

    IF v_distinct <> v_invitees THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Duplicate invitees';
    END IF;

    SET v_fingerprint = SHA2(
        JSON_ARRAY(p_organizer_id, p_restaurant_id, p_slot_id, CAST(p_invitee_emails AS CHAR)),
        256
    );

    START TRANSACTION;

    -- 1. lock the organizer
    SELECT id, email, name INTO v_locked_organizer, v_organizer_email, v_organizer_name
    FROM app_user
    WHERE id = p_organizer_id AND role = 'CUSTOMER'
    FOR UPDATE;

    IF v_locked_organizer IS NULL THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Customer does not exist';
    END IF;

    -- 2. register the request (or find the earlier one) and lock it
    INSERT INTO command_result (
        request_id, customer_id, operation,
        request_fingerprint, result_code
    )
    VALUES (
        p_request_id, p_organizer_id, 'group_create',
        v_fingerprint, NULL
    )
    ON DUPLICATE KEY UPDATE id = LAST_INSERT_ID(id);

    SELECT customer_id, request_fingerprint, result_code, result_payload
    INTO v_existing_customer, v_existing_fingerprint,
         v_existing_result, v_existing_payload
    FROM command_result
    WHERE request_id = p_request_id
    FOR UPDATE;

    IF v_existing_customer <> p_organizer_id
       OR v_existing_fingerprint <> v_fingerprint THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Request ID reused with different parameters';
    END IF;

    IF v_existing_result IS NOT NULL THEN
        COMMIT;
        SELECT v_existing_payload AS result;
        LEAVE proc;
    END IF;

    -- invitees must be other, registered customers
    SELECT COUNT(*) INTO v_found
    FROM JSON_TABLE(p_invitee_emails, '$[*]' COLUMNS (email VARCHAR(255) CHARACTER SET utf8mb4 COLLATE utf8mb4_0900_ai_ci PATH '$')) AS jt
    JOIN app_user u
      ON u.email = jt.email
     AND u.role = 'CUSTOMER';

    SELECT COUNT(*) INTO v_self
    FROM JSON_TABLE(p_invitee_emails, '$[*]' COLUMNS (email VARCHAR(255) CHARACTER SET utf8mb4 COLLATE utf8mb4_0900_ai_ci PATH '$')) AS jt
    WHERE jt.email = v_organizer_email;

    IF v_self > 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'The organizer cannot invite themselves';
    END IF;

    IF v_found <> v_invitees THEN
        SET v_outcome = 'UNKNOWN_INVITEE';
    END IF;

    -- 3. lock the restaurant slot, then check it
    IF v_outcome IS NULL THEN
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
    END IF;

    IF v_outcome IS NULL AND member_slot_busy(p_organizer_id, p_slot_id, NULL) THEN
        SET v_outcome = 'MEMBER_SLOT_CONFLICT';
    END IF;

    -- the smallest free table for the whole invited party (ties: lowest id)
    IF v_outcome IS NULL THEN
        SELECT t.id INTO v_table_id
        FROM dining_table t
        WHERE t.restaurant_id = p_restaurant_id
          AND t.capacity >= v_invitees + 1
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

    SET v_deadline = NOW() + INTERVAL c_hold_minutes MINUTE;

    INSERT INTO group_booking (
        request_id, organizer_id, restaurant_id, slot_id,
        table_id, guests, status, deadline_at
    )
    VALUES (
        p_request_id, p_organizer_id, p_restaurant_id, p_slot_id,
        v_table_id, v_invitees + 1, 'PENDING', v_deadline
    );

    SET v_group_id = LAST_INSERT_ID();

    INSERT INTO group_member (group_id, user_id, response, responded_at)
    VALUES (v_group_id, p_organizer_id, 'ACCEPTED', NOW());

    INSERT INTO group_member (group_id, user_id, response)
    SELECT v_group_id, u.id, 'INVITED'
    FROM JSON_TABLE(p_invitee_emails, '$[*]' COLUMNS (email VARCHAR(255) CHARACTER SET utf8mb4 COLLATE utf8mb4_0900_ai_ci PATH '$')) AS jt
    JOIN app_user u
      ON u.email = jt.email
     AND u.role = 'CUSTOMER';

    INSERT INTO table_allocation (group_id, table_id, slot_id)
    VALUES (v_group_id, v_table_id, p_slot_id);

    -- every invitee is told (the organizer is the first member and already knows)
    CALL notify_group(v_group_id, p_organizer_id, 'GROUP_INVITE',
        CONCAT(v_organizer_name, ' invited you to ', describe_slot(p_restaurant_id, p_slot_id),
               '. Answer within ', c_hold_minutes, ' minutes.'));

    UPDATE command_result
    SET result_code = 'GROUP_CREATED',
        result_payload = JSON_OBJECT(
            'code', 'GROUP_CREATED',
            'group_id', v_group_id,
            'table_id', v_table_id,
            'deadline_at', DATE_FORMAT(v_deadline, '%Y-%m-%dT%H:%i:%s')
        )
    WHERE request_id = p_request_id;

    COMMIT;

    SELECT JSON_OBJECT(
        'code', 'GROUP_CREATED',
        'group_id', v_group_id,
        'table_id', v_table_id,
        'deadline_at', DATE_FORMAT(v_deadline, '%Y-%m-%dT%H:%i:%s')
    ) AS result;
END$$

DROP PROCEDURE IF EXISTS respond_group$$

-- An invited member accepts or declines (p_response is 'accept' or 'decline'). Repeating a response is safe.
--   {"code":"RESPONDED","group_id":N,"response":"ACCEPTED"|"DECLINED"}
--   {"code":"NOT_INVITED"}             not a member, or the organizer (who is always accepted)
--   {"code":"GROUP_CLOSED"}            the group is confirmed, cancelled or expired
--   {"code":"GROUP_EXPIRED"}           the deadline has passed (the sweeper expires the group)
--   {"code":"MEMBER_SLOT_CONFLICT"}    accepting would give the member two bookings in the slot
CREATE PROCEDURE respond_group(
    IN p_group_id BIGINT,
    IN p_user_id BIGINT,
    IN p_response VARCHAR(10)
)
proc: BEGIN
    DECLARE v_locked_user BIGINT DEFAULT NULL;
    DECLARE v_group BIGINT DEFAULT NULL;
    DECLARE v_organizer BIGINT;
    DECLARE v_restaurant BIGINT;
    DECLARE v_name VARCHAR(100);
    DECLARE v_slot BIGINT;
    DECLARE v_status VARCHAR(20);
    DECLARE v_deadline DATETIME;
    DECLARE v_current VARCHAR(10) DEFAULT NULL;
    DECLARE v_new VARCHAR(10);
    DECLARE v_outcome VARCHAR(40) DEFAULT NULL;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    IF p_group_id IS NULL OR p_user_id IS NULL
       OR p_response IS NULL OR p_response NOT IN ('accept', 'decline') THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Invalid group response parameters';
    END IF;

    SET v_new = IF(p_response = 'accept', 'ACCEPTED', 'DECLINED');

    START TRANSACTION;

    -- 1. lock the member (serialises this member's accepts and bookings)
    SELECT id INTO v_locked_user
    FROM app_user
    WHERE id = p_user_id AND role = 'CUSTOMER'
    FOR UPDATE;

    IF v_locked_user IS NULL THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Customer does not exist';
    END IF;

    -- 3. lock the group
    SELECT id, organizer_id, restaurant_id, slot_id, status, deadline_at
    INTO v_group, v_organizer, v_restaurant, v_slot, v_status, v_deadline
    FROM group_booking
    WHERE id = p_group_id
    FOR UPDATE;

    IF v_group IS NULL THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Group not found';
    END IF;

    SELECT response INTO v_current
    FROM group_member
    WHERE group_id = p_group_id AND user_id = p_user_id
    FOR UPDATE;

    IF v_current IS NULL OR v_organizer = p_user_id THEN
        SET v_outcome = 'NOT_INVITED';
    ELSEIF v_status <> 'PENDING' THEN
        SET v_outcome = 'GROUP_CLOSED';
    ELSEIF v_deadline <= NOW() THEN
        SET v_outcome = 'GROUP_EXPIRED';
    ELSEIF v_new = 'ACCEPTED' AND v_current <> 'ACCEPTED'
           AND member_slot_busy(p_user_id, v_slot, p_group_id) THEN
        SET v_outcome = 'MEMBER_SLOT_CONFLICT';
    END IF;

    IF v_outcome IS NOT NULL THEN
        ROLLBACK;
        SELECT JSON_OBJECT('code', v_outcome) AS result;
        LEAVE proc;
    END IF;

    UPDATE group_member
    SET response = v_new, responded_at = NOW()
    WHERE group_id = p_group_id AND user_id = p_user_id;

    -- tell the organizer, but only when the answer actually changed (a repeat is silent)
    IF v_current <> v_new THEN
        SELECT name INTO v_name FROM app_user WHERE id = p_user_id;
        CALL notify_user(v_organizer, 'GROUP_RESPONSE',
            CONCAT(v_name, IF(v_new = 'ACCEPTED', ' joined', ' declined'), ' your group at ',
                   describe_slot(v_restaurant, v_slot), '.'),
            CONCAT('/group.jsp?id=', p_group_id));
    END IF;

    COMMIT;

    SELECT JSON_OBJECT(
        'code', 'RESPONDED',
        'group_id', p_group_id,
        'response', v_new
    ) AS result;
END$$

DROP PROCEDURE IF EXISTS confirm_group$$

-- The organizer turns the hold into one reservation for the accepted members. Repeating it returns the same
-- reservation, whatever request id is used.
--   {"code":"GROUP_CONFIRMED","group_id":N,"reservation_id":N,"table_id":N,"guests":N}
--   {"code":"NOT_ORGANIZER"}           only the organizer can confirm
--   {"code":"GROUP_CLOSED"}            cancelled or expired earlier
--   {"code":"GROUP_EXPIRED"}           the deadline had passed, so the group was expired now
--   {"code":"MEMBER_SLOT_CONFLICT"}    defence in depth: an accepted member is booked elsewhere in the slot
CREATE PROCEDURE confirm_group(
    IN p_request_id VARCHAR(100),
    IN p_group_id BIGINT,
    IN p_organizer_id BIGINT
)
proc: BEGIN
    DECLARE v_locked_organizer BIGINT DEFAULT NULL;
    DECLARE v_existing_customer BIGINT DEFAULT NULL;
    DECLARE v_existing_fingerprint CHAR(64);
    DECLARE v_existing_result VARCHAR(40);
    DECLARE v_existing_payload JSON;
    DECLARE v_fingerprint CHAR(64);
    DECLARE v_group BIGINT DEFAULT NULL;
    DECLARE v_group_organizer BIGINT;
    DECLARE v_restaurant BIGINT;
    DECLARE v_slot BIGINT;
    DECLARE v_table BIGINT;
    DECLARE v_status VARCHAR(20);
    DECLARE v_deadline DATETIME;
    DECLARE v_reservation BIGINT DEFAULT NULL;
    DECLARE v_accepted INT DEFAULT 0;
    DECLARE v_conflicts INT DEFAULT 0;
    DECLARE v_payload JSON;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    IF p_request_id IS NULL OR p_request_id = ''
       OR p_group_id IS NULL OR p_organizer_id IS NULL THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Invalid group confirmation parameters';
    END IF;

    SET v_fingerprint = SHA2(JSON_ARRAY(p_organizer_id, p_group_id), 256);

    START TRANSACTION;

    -- 1. lock the organizer
    SELECT id INTO v_locked_organizer
    FROM app_user
    WHERE id = p_organizer_id AND role = 'CUSTOMER'
    FOR UPDATE;

    IF v_locked_organizer IS NULL THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Customer does not exist';
    END IF;

    -- 2. register the request (or find the earlier one) and lock it
    INSERT INTO command_result (
        request_id, customer_id, operation,
        request_fingerprint, result_code
    )
    VALUES (
        p_request_id, p_organizer_id, 'group_confirm',
        v_fingerprint, NULL
    )
    ON DUPLICATE KEY UPDATE id = LAST_INSERT_ID(id);

    SELECT customer_id, request_fingerprint, result_code, result_payload
    INTO v_existing_customer, v_existing_fingerprint,
         v_existing_result, v_existing_payload
    FROM command_result
    WHERE request_id = p_request_id
    FOR UPDATE;

    IF v_existing_customer <> p_organizer_id
       OR v_existing_fingerprint <> v_fingerprint THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Request ID reused with different parameters';
    END IF;

    IF v_existing_result IS NOT NULL THEN
        COMMIT;
        SELECT v_existing_payload AS result;
        LEAVE proc;
    END IF;

    -- 3. lock the group: confirmation and expiry both decide here
    SELECT id, organizer_id, restaurant_id, slot_id, table_id, status, deadline_at, reservation_id
    INTO v_group, v_group_organizer, v_restaurant, v_slot, v_table, v_status, v_deadline, v_reservation
    FROM group_booking
    WHERE id = p_group_id
    FOR UPDATE;

    IF v_group IS NULL THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Group not found';
    END IF;

    IF v_group_organizer <> p_organizer_id THEN
        ROLLBACK;
        SELECT JSON_OBJECT('code', 'NOT_ORGANIZER') AS result;
        LEAVE proc;
    END IF;

    -- already confirmed by an earlier request: same reservation, nothing new
    IF v_status = 'CONFIRMED' THEN
        SELECT guests INTO v_accepted FROM reservation WHERE id = v_reservation;
        SET v_payload = JSON_OBJECT(
            'code', 'GROUP_CONFIRMED',
            'group_id', p_group_id,
            'reservation_id', v_reservation,
            'table_id', v_table,
            'guests', v_accepted
        );
        UPDATE command_result
        SET result_code = 'GROUP_CONFIRMED',
            reservation_id = v_reservation,
            result_payload = v_payload
        WHERE request_id = p_request_id;
        COMMIT;
        SELECT v_payload AS result;
        LEAVE proc;
    END IF;

    IF v_status <> 'PENDING' THEN
        ROLLBACK;
        SELECT JSON_OBJECT('code', 'GROUP_CLOSED') AS result;
        LEAVE proc;
    END IF;

    -- too late: expire it here so the outcome is final, whichever of confirm and the sweeper got the lock first
    IF v_deadline <= NOW() THEN
        UPDATE group_booking SET status = 'EXPIRED' WHERE id = p_group_id;
        DELETE FROM table_allocation WHERE group_id = p_group_id;
        CALL notify_group(p_group_id, 0, 'GROUP_EXPIRED',
            CONCAT('The group at ', describe_slot(v_restaurant, v_slot),
                   ' was not confirmed in time, so the table was released.'));
        SET v_payload = JSON_OBJECT('code', 'GROUP_EXPIRED');
        UPDATE command_result
        SET result_code = 'GROUP_EXPIRED', result_payload = v_payload
        WHERE request_id = p_request_id;
        COMMIT;
        SELECT v_payload AS result;
        LEAVE proc;
    END IF;

    SELECT COUNT(*) INTO v_accepted
    FROM group_member
    WHERE group_id = p_group_id AND response = 'ACCEPTED';

    -- accepted seats are protected by member_slot_busy, so this should never fire
    SELECT COUNT(*) INTO v_conflicts
    FROM group_member m
    WHERE m.group_id = p_group_id
      AND m.response = 'ACCEPTED'
      AND member_slot_busy(m.user_id, v_slot, p_group_id);

    IF v_conflicts > 0 THEN
        ROLLBACK;
        SELECT JSON_OBJECT('code', 'MEMBER_SLOT_CONFLICT') AS result;
        LEAVE proc;
    END IF;

    INSERT INTO reservation (
        request_id, customer_id, table_id,
        slot_id, guests, status
    )
    VALUES (
        p_request_id, p_organizer_id, v_table,
        v_slot, v_accepted, 'CONFIRMED'
    );

    SET v_reservation = LAST_INSERT_ID();

    -- the hold becomes the reservation's allocation (same row, so the table never becomes free in between)
    UPDATE table_allocation
    SET reservation_id = v_reservation, group_id = NULL
    WHERE group_id = p_group_id;

    UPDATE group_booking
    SET status = 'CONFIRMED', reservation_id = v_reservation
    WHERE id = p_group_id;

    -- members who have not declined are told (the organizer just did it)
    CALL notify_group(p_group_id, p_organizer_id, 'GROUP_CONFIRMED',
        CONCAT('Group booking confirmed: ', describe_slot(v_restaurant, v_slot), '.'));

    SET v_payload = JSON_OBJECT(
        'code', 'GROUP_CONFIRMED',
        'group_id', p_group_id,
        'reservation_id', v_reservation,
        'table_id', v_table,
        'guests', v_accepted
    );

    UPDATE command_result
    SET result_code = 'GROUP_CONFIRMED',
        reservation_id = v_reservation,
        result_payload = v_payload
    WHERE request_id = p_request_id;

    COMMIT;

    SELECT v_payload AS result;
END$$

DROP PROCEDURE IF EXISTS cancel_group$$

-- The organizer releases a pending group's table. A confirmed group is cancelled through cancel_booking.
--   {"code":"GROUP_CANCELLED","group_id":N}   (also when it was already cancelled)
--   {"code":"NOT_ORGANIZER"}
--   {"code":"GROUP_CLOSED"}                   confirmed or expired
CREATE PROCEDURE cancel_group(
    IN p_group_id BIGINT,
    IN p_organizer_id BIGINT
)
proc: BEGIN
    DECLARE v_locked_organizer BIGINT DEFAULT NULL;
    DECLARE v_group BIGINT DEFAULT NULL;
    DECLARE v_group_organizer BIGINT;
    DECLARE v_restaurant BIGINT;
    DECLARE v_slot BIGINT;
    DECLARE v_status VARCHAR(20);

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    IF p_group_id IS NULL OR p_organizer_id IS NULL THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Invalid group cancellation parameters';
    END IF;

    START TRANSACTION;

    SELECT id INTO v_locked_organizer
    FROM app_user
    WHERE id = p_organizer_id AND role = 'CUSTOMER'
    FOR UPDATE;

    IF v_locked_organizer IS NULL THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Customer does not exist';
    END IF;

    SELECT id, organizer_id, restaurant_id, slot_id, status
    INTO v_group, v_group_organizer, v_restaurant, v_slot, v_status
    FROM group_booking
    WHERE id = p_group_id
    FOR UPDATE;

    IF v_group IS NULL THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Group not found';
    END IF;

    IF v_group_organizer <> p_organizer_id THEN
        ROLLBACK;
        SELECT JSON_OBJECT('code', 'NOT_ORGANIZER') AS result;
        LEAVE proc;
    END IF;

    IF v_status IN ('CONFIRMED', 'EXPIRED') THEN
        ROLLBACK;
        SELECT JSON_OBJECT('code', 'GROUP_CLOSED') AS result;
        LEAVE proc;
    END IF;

    IF v_status = 'PENDING' THEN
        UPDATE group_booking SET status = 'CANCELLED' WHERE id = p_group_id;
        DELETE FROM table_allocation WHERE group_id = p_group_id;
        CALL notify_group(p_group_id, p_organizer_id, 'GROUP_CANCELLED',
            CONCAT('The organizer cancelled the group at ', describe_slot(v_restaurant, v_slot), '.'));
    END IF;

    COMMIT;

    SELECT JSON_OBJECT('code', 'GROUP_CANCELLED', 'group_id', p_group_id) AS result;
END$$

DROP PROCEDURE IF EXISTS expire_group$$

-- System command, called by the worker's expiry sweeper (and safe to repeat or to call early).
--   {"code":"GROUP_EXPIRED","group_id":N}   the group was PENDING and past its deadline, and is now expired
--   {"code":"NOOP","status":"..."}          nothing to do (already decided, or the deadline has not passed)
CREATE PROCEDURE expire_group(
    IN p_group_id BIGINT
)
proc: BEGIN
    DECLARE v_group BIGINT DEFAULT NULL;
    DECLARE v_restaurant BIGINT;
    DECLARE v_slot BIGINT;
    DECLARE v_status VARCHAR(20);
    DECLARE v_deadline DATETIME;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    IF p_group_id IS NULL THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Invalid group parameters';
    END IF;

    START TRANSACTION;

    SELECT id, restaurant_id, slot_id, status, deadline_at
    INTO v_group, v_restaurant, v_slot, v_status, v_deadline
    FROM group_booking
    WHERE id = p_group_id
    FOR UPDATE;

    IF v_group IS NULL THEN
        ROLLBACK;
        SELECT JSON_OBJECT('code', 'NOOP', 'status', 'NOT_FOUND') AS result;
        LEAVE proc;
    END IF;

    IF v_status <> 'PENDING' OR v_deadline > NOW() THEN
        ROLLBACK;
        SELECT JSON_OBJECT('code', 'NOOP', 'status', v_status) AS result;
        LEAVE proc;
    END IF;

    UPDATE group_booking SET status = 'EXPIRED' WHERE id = p_group_id;
    DELETE FROM table_allocation WHERE group_id = p_group_id;
    CALL notify_group(p_group_id, 0, 'GROUP_EXPIRED',
        CONCAT('The group at ', describe_slot(v_restaurant, v_slot),
               ' was not confirmed in time, so the table was released.'));

    COMMIT;

    SELECT JSON_OBJECT('code', 'GROUP_EXPIRED', 'group_id', p_group_id) AS result;
END$$

DROP PROCEDURE IF EXISTS list_expired_groups$$

-- Ids of the pending groups whose deadline has passed: what the expiry sweeper hands to expire_group.
-- Read-only, so no locks are held; expire_group re-checks everything under the group lock.
CREATE PROCEDURE list_expired_groups()
BEGIN
    SELECT id AS group_id
    FROM group_booking
    WHERE status = 'PENDING'
      AND deadline_at <= NOW()
    ORDER BY deadline_at, id
    LIMIT 100;
END$$

DELIMITER ;
