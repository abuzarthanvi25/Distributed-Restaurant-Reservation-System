-- Group booking procedures: STUBS.
--
-- The schema (group_booking, group_member, table_allocation.group_id), the Java layer and the UI screens exist.
-- The logic that sits between them does not: every command below refuses with SQLSTATE 45000, which the worker
-- turns into a REJECTED reply and the web app shows as "This group request could not be completed."
--
-- Fill the bodies in here. The previous implementation (hold at creation, organizer confirms, 15 minute deadline,
-- one outcome for confirm racing with expiry, member_slot_busy conflict rule, notifications written in the same
-- transaction) is in git history:
--     git show 01d36ea:db/group_commands.sql      (procedures)
--     git show 3048b08:db/group_commands.sql      (the same, with notifications)
-- Rules it followed, which the Java layer and the UI assume: see documentation/context/context.md
-- ("Group bookings (as built)"). Note: when you bring member_slot_busy back, book_table must call it again (see
-- git show 3048b08:db/booking_commands.sql), and cancel_booking must cancel the group of a cancelled reservation.
--
-- Loaded after booking_commands.sql (see compose.yaml and db/migrations/004_group_booking.sql).

DELIMITER $$

DROP FUNCTION IF EXISTS member_slot_busy$$

DROP PROCEDURE IF EXISTS create_group$$

-- STUB. Real result on success: {"code":"GROUP_CREATED","group_id":N,"table_id":N,"deadline_at":"..."}
CREATE PROCEDURE create_group(
    IN p_request_id VARCHAR(100),
    IN p_organizer_id BIGINT,
    IN p_restaurant_id BIGINT,
    IN p_slot_id BIGINT,
    IN p_invitee_emails JSON
)
BEGIN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Group bookings are not implemented (create_group)';
END$$

DROP PROCEDURE IF EXISTS respond_group$$

-- STUB. Real result on success: {"code":"RESPONDED","group_id":N,"response":"ACCEPTED"|"DECLINED"}
CREATE PROCEDURE respond_group(
    IN p_group_id BIGINT,
    IN p_user_id BIGINT,
    IN p_response VARCHAR(10)
)
BEGIN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Group bookings are not implemented (respond_group)';
END$$

DROP PROCEDURE IF EXISTS confirm_group$$

-- STUB. Real result on success: {"code":"GROUP_CONFIRMED","group_id":N,"reservation_id":N,"table_id":N,"guests":N}
CREATE PROCEDURE confirm_group(
    IN p_request_id VARCHAR(100),
    IN p_group_id BIGINT,
    IN p_organizer_id BIGINT
)
BEGIN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Group bookings are not implemented (confirm_group)';
END$$

DROP PROCEDURE IF EXISTS cancel_group$$

-- STUB. Real result on success: {"code":"GROUP_CANCELLED","group_id":N}
CREATE PROCEDURE cancel_group(
    IN p_group_id BIGINT,
    IN p_organizer_id BIGINT
)
BEGIN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Group bookings are not implemented (cancel_group)';
END$$

DROP PROCEDURE IF EXISTS expire_group$$

-- STUB. Called by the worker's expiry sweeper; does nothing. Real results: GROUP_EXPIRED, or NOOP with a status.
CREATE PROCEDURE expire_group(
    IN p_group_id BIGINT
)
BEGIN
    SELECT JSON_OBJECT('code', 'NOOP', 'status', 'NOT_IMPLEMENTED') AS result;
END$$

DROP PROCEDURE IF EXISTS list_expired_groups$$

-- STUB. Real version: ids of PENDING groups whose deadline has passed. The stub lists nothing.
CREATE PROCEDURE list_expired_groups()
BEGIN
    SELECT id AS group_id FROM group_booking WHERE 1 = 0;
END$$

DELIMITER ;
