-- Creates notification-service's own database and the user that owns it (POC 4, Stage 5). The same pattern as
-- usage-service's setup/create-database.sql.
--
-- Run by the one-shot Compose job notification-db-setup, as the server's administrator (smart_meter_admin), before the
-- migrations. Safe to run again: each statement checks first, or simply sets the same value again.
-- The password arrives as a psql variable (psql -v notification_password=...), so it is never written in this file.

-- 1. The user. No CREATE ROLE IF NOT EXISTS in PostgreSQL: the SELECT produces the statement only when the role is
--    missing, and \gexec runs whatever text it produced.
SELECT 'CREATE ROLE notification_app' WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'notification_app') \gexec
ALTER ROLE notification_app WITH LOGIN PASSWORD :'notification_password';   -- may connect; no other special rights

-- 2. The database, owned by that user: Alembic, running as notification_app, may then create and change its tables.
SELECT 'CREATE DATABASE notification OWNER notification_app'
WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = 'notification') \gexec

-- 3. Take back the default right of every role to connect: only the owner and the administrator may.
REVOKE CONNECT ON DATABASE notification FROM PUBLIC;

-- 4. The result, in the job's log.
SELECT datname, pg_get_userbyid(datdba) AS owner FROM pg_database WHERE datname = 'notification';
