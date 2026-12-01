-- Migration 005: in-app notifications.
--   * notification table
--   * book_table, cancel_booking and the group procedures write notifications in their own transaction
--     (helpers: describe_slot, describe_reservation, notify_user, notify_group)
--
-- Run ONCE on an existing database (fresh volumes already have all of this), as the MySQL root user,
-- in this order:
--   docker compose exec -T mysql sh -c 'mysql -u root -p"$MYSQL_ROOT_PASSWORD" gatherseat' < db/migrations/005_notifications.sql
--   docker compose exec -T mysql sh -c 'mysql -u root -p"$MYSQL_ROOT_PASSWORD" gatherseat' < db/booking_commands.sql
--   docker compose exec -T mysql sh -c 'mysql -u root -p"$MYSQL_ROOT_PASSWORD" gatherseat' < db/group_commands.sql
-- (the two command files are idempotent: they drop and recreate every procedure)

-- user_id deliberately has NO foreign key: the check would lock the user's row while a group procedure already
-- holds the group row, which breaks the lock order "user row first" and can deadlock.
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
