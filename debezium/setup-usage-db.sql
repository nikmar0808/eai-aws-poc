-- Prepares usage-service's database for Debezium (POC 4, Stage 4): the second connector reads usage-service's outbox.
--
-- Run by the one-shot Compose job debezium-usage-setup, as the administrator (smart_meter_admin), connected to the
-- database usage, after usage-service is healthy (its Flyway migrations have created the outbox table) and after
-- debezium-db-setup (which created the role debezium). Safe to run again.
--
-- The role debezium is the one of debezium/setup-db.sql: roles belong to the whole PostgreSQL server, databases do
-- not. wal_level=logical is also server-wide, so it is already set. What is new is per database: the right to connect
-- to this one, to read this one's outbox, and a publication here. A publication belongs to the database it was created
-- in, so usage needs its own; the slot (created by the connector) also belongs to one database.

-- 1. The least rights that let Debezium read this outbox and nothing else in this database.
GRANT CONNECT ON DATABASE usage TO debezium;      -- needed: create-database.sql took CONNECT away from PUBLIC
GRANT USAGE ON SCHEMA public TO debezium;
GRANT SELECT ON public.outbox TO debezium;

-- 2. The publication: inserts into usage-service's outbox only. Created by the administrator, which may create a
--    publication for any table; usage_app keeps owning the table.
SELECT 'CREATE PUBLICATION dbz_usage_outbox FOR TABLE public.outbox WITH (publish = ''insert'')'
WHERE NOT EXISTS (SELECT FROM pg_publication WHERE pubname = 'dbz_usage_outbox') \gexec

-- 3. The result, in the job's log.
SELECT current_database(), pubname, pubinsert, pubupdate, pubdelete FROM pg_publication WHERE pubname = 'dbz_usage_outbox';
