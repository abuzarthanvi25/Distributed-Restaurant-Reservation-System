CREATE TABLE IF NOT EXISTS app_user (
    id BIGINT PRIMARY KEY AUTO_INCREMENT,
    name VARCHAR(100) NOT NULL,
    email VARCHAR(255) NOT NULL UNIQUE,
    password_hash VARCHAR(100) NULL,
    role ENUM('CUSTOMER', 'MANAGER') NOT NULL DEFAULT 'CUSTOMER'
);

CREATE TABLE IF NOT EXISTS restaurant (
    id BIGINT PRIMARY KEY AUTO_INCREMENT,
    name VARCHAR(150) NOT NULL,
    city VARCHAR(100) NOT NULL
);

CREATE TABLE IF NOT EXISTS dining_table (
    id BIGINT PRIMARY KEY AUTO_INCREMENT,
    restaurant_id BIGINT NOT NULL,
    table_number INT NOT NULL,
    capacity INT NOT NULL,
    FOREIGN KEY (restaurant_id) REFERENCES restaurant(id),
    UNIQUE KEY uq_restaurant_table (restaurant_id, table_number),
    CHECK (capacity > 0)
);

CREATE TABLE IF NOT EXISTS dining_slot (
    id BIGINT PRIMARY KEY AUTO_INCREMENT,
    starts_at DATETIME NOT NULL,
    ends_at DATETIME NOT NULL,
    CHECK (ends_at > starts_at)
);

CREATE TABLE IF NOT EXISTS reservation (
    id BIGINT PRIMARY KEY AUTO_INCREMENT,
    request_id VARCHAR(100) NOT NULL UNIQUE,
    customer_id BIGINT NOT NULL,
    table_id BIGINT NOT NULL,
    slot_id BIGINT NOT NULL,
    guests INT NOT NULL,
    status ENUM('CONFIRMED', 'CANCELLED') NOT NULL DEFAULT 'CONFIRMED',
    created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    -- 1 while CONFIRMED, NULL otherwise: lets MySQL enforce one active booking per member and slot
    active_flag TINYINT GENERATED ALWAYS AS (IF(status = 'CONFIRMED', 1, NULL)) STORED,
    FOREIGN KEY (customer_id) REFERENCES app_user(id),
    FOREIGN KEY (table_id) REFERENCES dining_table(id),
    FOREIGN KEY (slot_id) REFERENCES dining_slot(id),
    UNIQUE KEY uq_member_slot_active (customer_id, slot_id, active_flag),
    CHECK (guests > 0)
);

-- A group booking holds a table while members respond (status PENDING), then becomes one reservation.
CREATE TABLE IF NOT EXISTS group_booking (
    id BIGINT PRIMARY KEY AUTO_INCREMENT,
    request_id VARCHAR(100) NOT NULL UNIQUE,
    organizer_id BIGINT NOT NULL,
    restaurant_id BIGINT NOT NULL,
    slot_id BIGINT NOT NULL,
    table_id BIGINT NOT NULL,
    guests INT NOT NULL,                       -- invited headcount including the organizer
    status ENUM('PENDING', 'CONFIRMED', 'CANCELLED', 'EXPIRED') NOT NULL DEFAULT 'PENDING',
    deadline_at DATETIME NOT NULL,
    reservation_id BIGINT NULL,
    created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    FOREIGN KEY (organizer_id) REFERENCES app_user(id),
    FOREIGN KEY (restaurant_id) REFERENCES restaurant(id),
    FOREIGN KEY (slot_id) REFERENCES dining_slot(id),
    FOREIGN KEY (table_id) REFERENCES dining_table(id),
    FOREIGN KEY (reservation_id) REFERENCES reservation(id),
    KEY idx_group_pending_deadline (status, deadline_at),
    CHECK (guests > 1)
);

-- Membership is fixed when the group is created; only the response changes.
CREATE TABLE IF NOT EXISTS group_member (
    group_id BIGINT NOT NULL,
    user_id BIGINT NOT NULL,
    response ENUM('INVITED', 'ACCEPTED', 'DECLINED') NOT NULL DEFAULT 'INVITED',
    responded_at DATETIME NULL,
    PRIMARY KEY (group_id, user_id),
    FOREIGN KEY (group_id) REFERENCES group_booking(id),
    FOREIGN KEY (user_id) REFERENCES app_user(id),
    KEY idx_group_member_user (user_id)
);

-- One row per allocated table and slot. It belongs to a reservation or to a pending group hold.
-- uq_table_slot is the single backstop: holds and bookings can never overlap.
CREATE TABLE IF NOT EXISTS table_allocation (
    id BIGINT PRIMARY KEY AUTO_INCREMENT,
    reservation_id BIGINT NULL UNIQUE,
    group_id BIGINT NULL UNIQUE,
    table_id BIGINT NOT NULL,
    slot_id BIGINT NOT NULL,
    FOREIGN KEY (reservation_id) REFERENCES reservation(id),
    FOREIGN KEY (group_id) REFERENCES group_booking(id),
    FOREIGN KEY (table_id) REFERENCES dining_table(id),
    FOREIGN KEY (slot_id) REFERENCES dining_slot(id),
    UNIQUE KEY uq_table_slot (table_id, slot_id),
    CHECK ((reservation_id IS NULL) <> (group_id IS NULL))
);

CREATE TABLE IF NOT EXISTS restaurant_slot (
    restaurant_id BIGINT NOT NULL,
    slot_id BIGINT NOT NULL,
    PRIMARY KEY (restaurant_id, slot_id),
    FOREIGN KEY (restaurant_id) REFERENCES restaurant(id),
    FOREIGN KEY (slot_id) REFERENCES dining_slot(id)
);

CREATE TABLE IF NOT EXISTS command_result (
    id BIGINT PRIMARY KEY AUTO_INCREMENT,
    request_id VARCHAR(100) NOT NULL UNIQUE,
    customer_id BIGINT NOT NULL,
    operation VARCHAR(20) NOT NULL,
    request_fingerprint CHAR(64) NOT NULL,
    result_code VARCHAR(40) NULL,
    result_payload JSON NULL,
    reservation_id BIGINT NULL,
    created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    FOREIGN KEY (customer_id) REFERENCES app_user(id),
    FOREIGN KEY (reservation_id) REFERENCES reservation(id)
);

-- In-app notifications. The booking procedures insert them in the same transaction as the change they
-- announce, so a notification exists exactly when the change was committed. The web app only reads them and
-- marks them read.
-- user_id deliberately has NO foreign key: the check locks the user's row (shared), which breaks the lock order
-- "user row first, then the row of the thing being changed" and deadlocked group procedures that took the
-- group row before inserting a notification. Keep it that way if group procedures return.
CREATE TABLE IF NOT EXISTS notification (
    id BIGINT PRIMARY KEY AUTO_INCREMENT,
    user_id BIGINT NOT NULL,
    type VARCHAR(40) NOT NULL,
    message VARCHAR(300) NOT NULL,
    link VARCHAR(255) NULL,
    created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    read_at TIMESTAMP NULL,
    KEY idx_notification_user (user_id, id)
);