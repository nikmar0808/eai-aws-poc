-- Prepares PostgreSQL for Debezium (POC 4, Stage 3).
--
-- Run by the one-shot Compose job debezium-db-setup, as the database owner (smart_meter_admin), after the migrations
-- have created the outbox table. Safe to run again: every step either checks first or simply sets the same value.
-- The password arrives as a psql variable: psql -v dbz_password=... ; :'dbz_password' below inserts it as a quoted
-- SQL string, so the password is never written in this file or in the repository.
--
-- (Oracle comparison: creating a schema user with only the grants it needs; the REPLICATION attribute plays the part
-- that the LogMiner/GoldenGate privileges play there.)

-- 1. The user Debezium connects as. A role of its own, so its rights can be kept to the minimum and its activity is
--    visible separately (pg_stat_activity shows usename = debezium).
--    PostgreSQL has no CREATE ROLE IF NOT EXISTS. The SELECT builds the statement only when the role is missing, and
--    psql's \gexec runs whatever text the SELECT returned (nothing, on a second run).
SELECT 'CREATE ROLE debezium' WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'debezium') \gexec

-- LOGIN: may connect. Not a superuser, and owns nothing.
ALTER ROLE debezium WITH LOGIN PASSWORD :'dbz_password';

-- The right to open a replication connection and create a replication slot, which is how Debezium reads the change log
-- (WAL). On a plain PostgreSQL (Compose, kind) that is the role attribute REPLICATION. On Amazon RDS (POC 6, Stage 3)
-- the administrator is not a superuser and may not set that attribute ("Only roles with the REPLICATION attribute may
-- change the REPLICATION attribute"); RDS gives the same right through its own role rds_replication instead. The SELECT
-- writes whichever statement fits this server, and \gexec runs it.
SELECT CASE WHEN EXISTS (SELECT FROM pg_roles WHERE rolname = 'rds_replication')
            THEN 'GRANT rds_replication TO debezium'
            ELSE 'ALTER ROLE debezium WITH REPLICATION' END \gexec

-- 2. The least rights that let it read the outbox and nothing else.
GRANT CONNECT ON DATABASE smart_meter_warehouse TO debezium;   -- may connect to this database
GRANT USAGE ON SCHEMA public TO debezium;                      -- may see objects in the schema
GRANT SELECT ON public.outbox TO debezium;                     -- may read this one table (Debezium checks it at start)

-- 3. The publication: the list of tables whose changes PostgreSQL hands to logical-replication readers.
--    FOR TABLE public.outbox: only the outbox. The readings, the keys and every other table stay private.
--    publish = 'insert': only inserts are sent. The clean-up's DELETEs (and any UPDATE) never leave the database,
--    so nothing downstream ever sees them. Created here by the table's owner, because creating a publication for a
--    table needs ownership; Debezium is told not to create one itself (publication.autocreate.mode = disabled).
SELECT 'CREATE PUBLICATION dbz_outbox FOR TABLE public.outbox WITH (publish = ''insert'')'
WHERE NOT EXISTS (SELECT FROM pg_publication WHERE pubname = 'dbz_outbox') \gexec

-- 4. Show the result in the job's log: what the publication sends, and the role's attributes.
SELECT pubname, pubinsert, pubupdate, pubdelete FROM pg_publication WHERE pubname = 'dbz_outbox';
SELECT rolname, rolcanlogin, rolreplication, rolsuper FROM pg_roles WHERE rolname = 'debezium';
-- On RDS rolreplication shows f: the right comes from membership of rds_replication, listed here (no rows elsewhere).
SELECT r.rolname AS debezium_member_of FROM pg_auth_members m JOIN pg_roles r ON r.oid = m.roleid
WHERE m.member = (SELECT oid FROM pg_roles WHERE rolname = 'debezium');
