-- Apply after the group schema/procedures as MySQL root. Safe to reapply.
-- Triggers capture actual row changes in the SAME transaction as each procedure,
-- including the sweeper's group_expire and cancellation of confirmed bookings.
CREATE TABLE IF NOT EXISTS event_outbox (
    id BIGINT PRIMARY KEY AUTO_INCREMENT,
    event_id CHAR(36) NOT NULL UNIQUE,
    restaurant_id BIGINT NOT NULL,
    routing_key VARCHAR(160) NOT NULL,
    payload JSON NOT NULL,
    created_at TIMESTAMP(6) NOT NULL DEFAULT CURRENT_TIMESTAMP(6),
    published_at TIMESTAMP(6) NULL,
    INDEX idx_outbox_pending (published_at, restaurant_id, id)
) ENGINE=InnoDB;

DELIMITER $$
DROP PROCEDURE IF EXISTS enqueue_group_changed$$
CREATE PROCEDURE enqueue_group_changed(IN p_group_id BIGINT)
BEGIN
    DECLARE v_restaurant BIGINT;
    DECLARE v_slot BIGINT;
    DECLARE v_status VARCHAR(20);
    DECLARE v_reservation BIGINT;
    DECLARE v_users JSON;
    DECLARE v_event_id CHAR(36);

    SELECT restaurant_id, slot_id, status, reservation_id
    INTO v_restaurant, v_slot, v_status, v_reservation
    FROM group_booking WHERE id = p_group_id;
    SELECT JSON_ARRAYAGG(user_id) INTO v_users
    FROM group_member WHERE group_id = p_group_id;

    IF v_users IS NOT NULL THEN
        SET v_event_id = UUID();
        INSERT INTO event_outbox (event_id, restaurant_id, routing_key, payload)
        VALUES (v_event_id, v_restaurant,
                CONCAT('restaurant.', v_restaurant, '.group_changed'),
                JSON_OBJECT('version', 1, 'event_id', v_event_id,
                    'type', 'group_changed', 'user_ids', v_users,
                    'group_id', p_group_id, 'restaurant_id', v_restaurant,
                    'slot_id', v_slot, 'status', v_status,
                    'reservation_id', v_reservation));
    END IF;
END$$

-- Emit creation once the final fixed member exists, so all invitees are included.
DROP TRIGGER IF EXISTS group_members_created_event$$
CREATE TRIGGER group_members_created_event AFTER INSERT ON group_member
FOR EACH ROW
BEGIN
    DECLARE v_count INT;
    DECLARE v_guests INT;
    SELECT COUNT(*) INTO v_count FROM group_member WHERE group_id = NEW.group_id;
    SELECT guests INTO v_guests FROM group_booking WHERE id = NEW.group_id;
    IF v_count = v_guests THEN
        CALL enqueue_group_changed(NEW.group_id);
    END IF;
END$$

DROP TRIGGER IF EXISTS group_member_response_event$$
CREATE TRIGGER group_member_response_event AFTER UPDATE ON group_member
FOR EACH ROW
BEGIN
    IF NOT (OLD.response <=> NEW.response) THEN
        CALL enqueue_group_changed(NEW.group_id);
    END IF;
END$$

DROP TRIGGER IF EXISTS group_status_changed_event$$
CREATE TRIGGER group_status_changed_event AFTER UPDATE ON group_booking
FOR EACH ROW
BEGIN
    IF NOT (OLD.status <=> NEW.status)
       OR NOT (OLD.reservation_id <=> NEW.reservation_id) THEN
        CALL enqueue_group_changed(NEW.id);
    END IF;
END$$
DELIMITER ;
