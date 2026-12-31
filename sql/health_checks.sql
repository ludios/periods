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
