-- Migration 004: group bookings (documentation/context/context.md).
--   * group_booking and group_member tables
--   * table_allocation can hold a table for a pending group as well as for a reservation
--     (surrogate id, nullable reservation_id / group_id, exactly one of them set; uq_table_slot is unchanged)
--   * stored procedures: member_slot_busy, create_group, respond_group, confirm_group, cancel_group, expire_group
--   * book_table and cancel_booking are redefined (accepted group seats count as slot conflicts; cancelling a
--     group's reservation cancels the group)
--
-- Run ONCE on an existing database (fresh volumes already have all of this), as the MySQL root user,
-- in this order:
--   docker compose exec -T mysql sh -c 'mysql -u root -p"$MYSQL_ROOT_PASSWORD" gatherseat' < db/migrations/004_group_booking.sql
--   docker compose exec -T mysql sh -c 'mysql -u root -p"$MYSQL_ROOT_PASSWORD" gatherseat' < db/booking_commands.sql
--   docker compose exec -T mysql sh -c 'mysql -u root -p"$MYSQL_ROOT_PASSWORD" gatherseat' < db/group_commands.sql
-- (the two command files are idempotent: they drop and recreate every procedure)

CREATE TABLE IF NOT EXISTS group_booking (
    id BIGINT PRIMARY KEY AUTO_INCREMENT,
    request_id VARCHAR(100) NOT NULL UNIQUE,
    organizer_id BIGINT NOT NULL,
    restaurant_id BIGINT NOT NULL,
    slot_id BIGINT NOT NULL,
    table_id BIGINT NOT NULL,
    guests INT NOT NULL,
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

-- table_allocation: reservation_id stops being the primary key.
-- The foreign key on reservation_id keeps using its own index, so dropping the primary key is allowed.
ALTER TABLE table_allocation
    DROP PRIMARY KEY,
    ADD COLUMN id BIGINT NOT NULL AUTO_INCREMENT FIRST,
    ADD PRIMARY KEY (id),
    MODIFY COLUMN reservation_id BIGINT NULL,
    ADD COLUMN group_id BIGINT NULL AFTER reservation_id,
    ADD UNIQUE KEY uq_allocation_reservation (reservation_id),
    ADD UNIQUE KEY uq_allocation_group (group_id),
    ADD CONSTRAINT fk_allocation_group FOREIGN KEY (group_id) REFERENCES group_booking(id),
    ADD CONSTRAINT chk_allocation_owner CHECK ((reservation_id IS NULL) <> (group_id IS NULL));
