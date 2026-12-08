-- Creates usage-service's own database and the user that owns it (POC 4, Stage 4).
--
-- Run by the one-shot Compose job usage-db-setup, as the server's administrator (smart_meter_admin), before
-- usage-service starts. Safe to run again: each statement checks first, or simply sets the same value again.
-- The password arrives as a psql variable (psql -v usage_password=...), so it is never written in this file.
--
-- One PostgreSQL server holds two databases now: smart_meter_warehouse (python-validator's) and usage (this
-- service's). Each has its own owner, and neither service can read the other's tables. Production would usually give
-- usage-service a server of its own; one server here saves memory (lesson A7).

-- 1. The user. PostgreSQL has no CREATE ROLE IF NOT EXISTS: the SELECT produces the statement only when the role is
--    missing, and \gexec runs whatever text it produced (as in debezium/setup-db.sql).
SELECT 'CREATE ROLE usage_app' WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'usage_app') \gexec
ALTER ROLE usage_app WITH LOGIN PASSWORD :'usage_password';     -- may connect; no other special rights

-- 2. The database, owned by that user: Flyway, running as usage_app, may then create and change its tables.
--    CREATE DATABASE cannot run inside a transaction block; \gexec runs it on its own, so that is fine here.
SELECT 'CREATE DATABASE usage OWNER usage_app' WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = 'usage') \gexec

-- 3. By default every role may connect to every database (the PUBLIC grant). Take that back for this one, so only its
--    owner, the administrator, and roles granted CONNECT explicitly (Debezium, in debezium/setup-usage-db.sql) can.
REVOKE CONNECT ON DATABASE usage FROM PUBLIC;

-- 4. The result, in the job's log.
SELECT datname, pg_get_userbyid(datdba) AS owner FROM pg_database WHERE datname = 'usage';
