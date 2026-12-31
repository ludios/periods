/* Leave out CONTEXT, which has line numbers of our functions */
\set SHOW_CONTEXT never

/* Run tests as unprivileged user */
SET ROLE TO periods_unprivileged_user;

/* Ensure tables with periods are persistent */
CREATE UNLOGGED TABLE log (id bigint);
SELECT periods.add_system_time_period('log'); -- fails
ALTER TABLE log SET LOGGED;
SELECT periods.add_system_time_period('log'); -- passes
ALTER TABLE log SET UNLOGGED; -- fails
SELECT periods.add_system_versioning('log');
ALTER TABLE log_history SET UNLOGGED; -- fails
SELECT periods.drop_system_versioning('log', purge => true);
DROP TABLE log;

/* REINDEX fires event triggers in a read-only transaction, too, which can't correct anything then */
CREATE TABLE reindexed (id integer PRIMARY KEY);
SELECT periods.add_system_time_period('reindexed');
SELECT periods.add_system_versioning('reindexed');
RESET ROLE;
SET event_triggers TO off;
GRANT INSERT ON TABLE reindexed_history TO PUBLIC;
RESET event_triggers;
SET ROLE TO periods_unprivileged_user;
BEGIN READ ONLY;
REINDEX TABLE reindexed;
COMMIT;
SELECT periods.drop_system_versioning('reindexed', 'CASCADE', true);
DROP TABLE reindexed;

/* A table with SYSTEM VERSIONING and its history table must have the same columns */
CREATE TABLE same_columns_parent (id integer);
CREATE TABLE same_columns (val text) INHERITS (same_columns_parent);
SELECT periods.add_system_time_period('same_columns');
SELECT periods.add_system_versioning('same_columns');
ALTER TABLE same_columns ADD COLUMN extra text; -- fails
ALTER TABLE same_columns_history ADD COLUMN extra text; -- fails
ALTER TABLE same_columns RENAME COLUMN val TO value; -- fails
ALTER TABLE same_columns RENAME COLUMN system_time_end TO valid_to; -- fails
ALTER TABLE same_columns_parent ADD COLUMN extra text; -- fails
ALTER TABLE same_columns_parent RENAME COLUMN id TO key; -- fails
ALTER TABLE same_columns ALTER COLUMN val SET DEFAULT 'x', ALTER COLUMN val SET NOT NULL;
BEGIN;
SELECT periods.drop_system_versioning('same_columns');
ALTER TABLE same_columns_parent ADD COLUMN extra text;
SAVEPOINT s;
SELECT periods.add_system_versioning('same_columns'); -- fails
ROLLBACK TO SAVEPOINT s;
ALTER TABLE same_columns_history ADD COLUMN extra text;
SELECT periods.add_system_versioning('same_columns');
COMMIT;

/* The columns of a typed table can change together with its type */
CREATE TYPE typed_row AS (id integer, val text, system_time_start timestamptz, system_time_end timestamptz);
CREATE TABLE typed OF typed_row;
SELECT periods.add_system_time_period('typed');
SELECT periods.add_system_versioning('typed');
ALTER TYPE typed_row ADD ATTRIBUTE extra text CASCADE; -- fails
ALTER TYPE typed_row RENAME ATTRIBUTE val TO value CASCADE; -- fails
SELECT periods.drop_system_time_period('typed', 'CASCADE', true);
DROP TABLE typed;
DROP TYPE typed_row;

/* The triggers must be enabled, and mustn't be replaced */
ALTER TABLE same_columns DISABLE TRIGGER same_columns_system_time_write_history; -- fails
ALTER TABLE same_columns DISABLE TRIGGER USER; -- fails
ALTER TABLE same_columns ENABLE REPLICA TRIGGER same_columns_truncate; -- fails
ALTER TABLE same_columns ENABLE ALWAYS TRIGGER same_columns_truncate;
CREATE OR REPLACE TRIGGER same_columns_system_time_write_history AFTER INSERT OR UPDATE OR DELETE ON same_columns
    FOR EACH ROW WHEN (false) EXECUTE FUNCTION periods.write_history(); -- fails
CREATE OR REPLACE TRIGGER same_columns_truncate AFTER TRUNCATE ON same_columns
    FOR EACH STATEMENT EXECUTE FUNCTION suppress_redundant_updates_trigger(); -- fails
CREATE TRIGGER other BEFORE UPDATE ON same_columns FOR EACH ROW EXECUTE FUNCTION suppress_redundant_updates_trigger();
ALTER TABLE same_columns DISABLE TRIGGER other;
BEGIN;
SELECT periods.drop_system_versioning('same_columns');
ALTER TABLE same_columns DISABLE TRIGGER USER;
SELECT periods.add_system_versioning('same_columns'); -- fails
ROLLBACK;

/* A table that has such a problem already doesn't affect commands on an unrelated table */
RESET ROLE;
SET event_triggers TO off;
ALTER TABLE same_columns ADD COLUMN unnoticed text;
DROP TRIGGER same_columns_truncate ON same_columns;
RESET event_triggers;
SELECT periods._versioning_problems(ARRAY['same_columns', 'same_columns_history']::regclass[]);
SET ROLE TO periods_unprivileged_user;
CREATE TABLE unrelated (id integer);
ALTER TABLE unrelated ADD COLUMN val text;
DROP TABLE unrelated;
ALTER TABLE same_columns ALTER COLUMN val DROP DEFAULT; -- fails
SELECT periods.drop_system_time_period('same_columns', 'CASCADE', true);
DROP TABLE same_columns, same_columns_parent;
