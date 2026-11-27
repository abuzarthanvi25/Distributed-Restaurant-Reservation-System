-- Migration 001: password authentication for app_user.
-- Run ONCE on an existing database (fresh volumes already get the column from gatherseat_schema.sql):
--   docker compose exec -T mysql sh -c 'mysql -u gatherseat -p"$MYSQL_PASSWORD" gatherseat' < db/migrations/001_add_password_hash.sql

ALTER TABLE app_user ADD COLUMN password_hash VARCHAR(100) NULL AFTER email;

-- Dev password for the three seed users: GatherSeat#2026 (bcrypt, cost 12). Development only.
UPDATE app_user
SET password_hash = '$2a$12$o3P1qRsneeGnUX/qi20H6.KiCG8HfvbA1YnZPOPMFCP7r1E1SAiUK'
WHERE email IN ('customer1@gatherseat.test', 'customer2@gatherseat.test', 'manager@gatherseat.test')
  AND password_hash IS NULL;
