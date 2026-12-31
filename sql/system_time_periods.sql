/* Leave out CONTEXT, which has line numbers of our functions */
\set SHOW_CONTEXT never

/* Run tests as unprivileged user */
SET ROLE TO periods_unprivileged_user;

/* SYSTEM_TIME with date */

BEGIN;
SELECT transaction_timestamp()::date AS xd,
       transaction_timestamp()::timestamp AS xts,
       transaction_timestamp() AS xtstz
\gset

CREATE TABLE sysver_date (val text, start_date date, end_date date);
SELECT periods.add_system_time_period('sysver_date', 'start_date', 'end_date');
TABLE periods.periods;
INSERT INTO sysver_date DEFAULT VALUES;
SELECT val, start_date = :'xd' AS start_date_eq, end_date FROM sysver_date;
DROP TABLE sysver_date;

/* SYSTEM_TIME with timestamp without time zone */

CREATE TABLE sysver_ts (val text, start_ts timestamp without time zone, end_ts timestamp without time zone);
SELECT periods.add_system_time_period('sysver_ts', 'start_ts', 'end_ts');
TABLE periods.periods;
INSERT INTO sysver_ts DEFAULT VALUES;
SELECT val, start_ts = :'xts' AS start_ts_eq, end_ts FROM sysver_ts;
DROP TABLE sysver_ts;

/* SYSTEM_TIME with timestamp with time zone */

CREATE TABLE sysver_tstz (val text, start_tstz timestamp with time zone, end_tstz timestamp with time zone);
SELECT periods.add_system_time_period('sysver_tstz', 'start_tstz', 'end_tstz');
TABLE periods.periods;
INSERT INTO sysver_tstz DEFAULT VALUES;
SELECT val, start_tstz = :'xtstz' AS start_tstz_eq, end_tstz FROM sysver_tstz;
DROP TABLE sysver_tstz;

COMMIT;


/* Basic SYSTEM_TIME periods with CASCADE/purge */

CREATE TABLE sysver (val text);
SELECT periods.add_system_time_period('sysver', 'startname');
SELECT periods.drop_system_time_period('sysver', drop_behavior => 'CASCADE', purge => true);
SELECT periods.add_system_time_period('sysver', end_column_name => 'endname');
SELECT periods.drop_system_time_period('sysver', drop_behavior => 'CASCADE', purge => true);
SELECT periods.add_system_time_period('sysver', 'startname', 'endname');
TABLE periods.periods;
TABLE periods.system_time_periods;
SELECT periods.drop_system_time_period('sysver', drop_behavior => 'CASCADE', purge => true);
SELECT periods.add_system_time_period('sysver', 'endname', 'startname',
        bounds_check_constraint => 'b',
        infinity_check_constraint => 'i',
        generated_always_trigger => 'g',
        write_history_trigger => 'w',
        truncate_trigger => 't');
TABLE periods.periods;
TABLE periods.system_time_periods;
SELECT periods.drop_system_time_period('sysver', drop_behavior => 'CASCADE', purge => true);
SELECT periods.add_system_time_period('sysver');
DROP TABLE sysver;
TABLE periods.periods;
TABLE periods.system_time_periods;


/* Without purge, the columns and the bounds constraint stay, and are found again */
CREATE TABLE again (val text);
SELECT periods.add_system_time_period('again', bounds_check_constraint => 'c');
SELECT periods.drop_system_time_period('again');
SELECT conname, pg_get_constraintdef(oid) FROM pg_constraint WHERE conrelid = 'again'::regclass AND contype = 'c';
SELECT periods.add_system_time_period('again');
TABLE periods.periods;
SELECT conname, pg_get_constraintdef(oid) FROM pg_constraint WHERE conrelid = 'again'::regclass AND contype = 'c' ORDER BY conname;
DROP TABLE again;


/* A history table can't have a period itself */
CREATE TABLE nested (val text);
SELECT periods.add_system_time_period('nested');
SELECT periods.add_system_versioning('nested');
SELECT periods.add_system_time_period('nested_history', 'start2', 'end2'); -- fails
SELECT periods.drop_system_versioning('nested', drop_behavior => 'CASCADE', purge => true);
DROP TABLE nested;

/* A NOT NULL constraint that existing rows violate isn't enough */
CREATE TABLE not_valid (id integer, s timestamp with time zone, e timestamp with time zone);
INSERT INTO not_valid VALUES (1, NULL, 'infinity');
ALTER TABLE not_valid ADD CONSTRAINT s_not_null NOT NULL s NOT VALID;
SELECT periods.add_system_time_period('not_valid', 's', 'e'); -- fails
UPDATE not_valid SET s = '-infinity';
SELECT periods.add_system_time_period('not_valid', 's', 'e');
SELECT convalidated FROM pg_constraint WHERE conname = 's_not_null';
DROP TABLE not_valid;
