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

CREATE TABLE IF NOT EXISTS dining_area (
    id BIGINT PRIMARY KEY AUTO_INCREMENT,
    restaurant_id BIGINT NOT NULL,
    name VARCHAR(60) NOT NULL,
    kind ENUM('HALL', 'PATIO', 'TERRACE', 'PRIVATE', 'BAR') NOT NULL DEFAULT 'HALL',
    sort_order INT NOT NULL DEFAULT 0,
    FOREIGN KEY (restaurant_id) REFERENCES restaurant(id),
    UNIQUE KEY uq_area_name (restaurant_id, name)
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS dining_table (
    id BIGINT PRIMARY KEY AUTO_INCREMENT,
    restaurant_id BIGINT NOT NULL,
    table_number INT NOT NULL,
    capacity INT NOT NULL,
    -- Floor plan (migration 007). Display only: booking never reads these. width = 0 means "not laid out yet".
    area_id BIGINT NULL,
    shape ENUM('ROUND', 'SQUARE', 'RECTANGLE') NULL,
    placement ENUM('STANDARD', 'WINDOW', 'BOOTH', 'BAR', 'OUTDOOR', 'PRIVATE') NOT NULL DEFAULT 'STANDARD',
    pos_col SMALLINT UNSIGNED NOT NULL DEFAULT 0,
    pos_row SMALLINT UNSIGNED NOT NULL DEFAULT 0,
    width SMALLINT UNSIGNED NOT NULL DEFAULT 0,
    height SMALLINT UNSIGNED NOT NULL DEFAULT 0,
    FOREIGN KEY (restaurant_id) REFERENCES restaurant(id),
    CONSTRAINT fk_table_area FOREIGN KEY (area_id) REFERENCES dining_area(id),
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

CREATE TABLE IF NOT EXISTS restaurant_slot (
    restaurant_id BIGINT NOT NULL,
    slot_id BIGINT NOT NULL,
    PRIMARY KEY (restaurant_id, slot_id),
    FOREIGN KEY (restaurant_id) REFERENCES restaurant(id),
    FOREIGN KEY (slot_id) REFERENCES dining_slot(id)
);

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
    -- 1 while WAITING or OFFERED, NULL otherwise: prevents duplicate active entries per customer/restaurant/slot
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
    -- 1 while OFFERED, NULL otherwise: at most one active offer per customer and slot across restaurants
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

CREATE TABLE IF NOT EXISTS table_allocation (
    id BIGINT PRIMARY KEY AUTO_INCREMENT,
    reservation_id BIGINT NULL UNIQUE,
    group_id BIGINT NULL UNIQUE,
    offer_id BIGINT NULL UNIQUE,
    table_id BIGINT NOT NULL,
    slot_id BIGINT NOT NULL,
    FOREIGN KEY (reservation_id) REFERENCES reservation(id),
    FOREIGN KEY (group_id) REFERENCES group_booking(id),
    FOREIGN KEY (offer_id) REFERENCES waitlist_offer(id),
    FOREIGN KEY (table_id) REFERENCES dining_table(id),
    FOREIGN KEY (slot_id) REFERENCES dining_slot(id),
    UNIQUE KEY uq_table_slot (table_id, slot_id),
    CONSTRAINT chk_alloc_owner CHECK (
        (reservation_id IS NOT NULL AND group_id IS NULL AND offer_id IS NULL)
        OR (reservation_id IS NULL AND group_id IS NOT NULL AND offer_id IS NULL)
        OR (reservation_id IS NULL AND group_id IS NULL AND offer_id IS NOT NULL)
    )
) ENGINE=InnoDB;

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

CREATE TABLE IF NOT EXISTS schema_migrations (
    version VARCHAR(64) PRIMARY KEY,
    description VARCHAR(255) NOT NULL,
    applied_at TIMESTAMP(6) NOT NULL DEFAULT CURRENT_TIMESTAMP(6)
) ENGINE=InnoDB;