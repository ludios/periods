/* Leave out CONTEXT, which has line numbers of our functions */
\set SHOW_CONTEXT never

/* Run tests as unprivileged user */
SET ROLE TO periods_unprivileged_user;

/*
 * If anything we store as "name" is renamed, we need to update our catalogs or
 * throw an error.
 */

/* periods */
CREATE TABLE rename_test(col1 text, col2 bigint, col3 time);
SELECT periods.add_system_time_period('rename_test', 's', 'e', excluded_column_names => ARRAY['col3']);
TABLE periods.periods;
ALTER TABLE rename_test RENAME s TO start;
ALTER TABLE rename_test RENAME e TO "end";
TABLE periods.periods;
ALTER TABLE rename_test RENAME start TO "s < e";
TABLE periods.periods;
ALTER TABLE rename_test RENAME "end" TO "embedded "" symbols";
TABLE periods.periods;
ALTER TABLE rename_test RENAME CONSTRAINT rename_test_system_time_check TO start_before_end;
TABLE periods.periods;

/* system_time_periods */
TABLE periods.system_time_periods;
ALTER TABLE rename_test RENAME col3 TO "COLUMN3"; -- fails
ALTER TABLE rename_test RENAME CONSTRAINT rename_test_e_infinity_check TO inf_check;
ALTER TRIGGER rename_test_system_time_generated_always ON rename_test RENAME TO generated_always;
ALTER TRIGGER rename_test_system_time_write_history ON rename_test RENAME TO write_history;
ALTER TRIGGER rename_test_truncate ON rename_test RENAME TO trunc;
TABLE periods.system_time_periods;

/* system_versioning */
SELECT periods.add_system_versioning('rename_test');
ALTER FUNCTION rename_test__as_of(timestamp with time zone) RENAME TO bumble_bee;
ALTER FUNCTION rename_test__between(timestamp with time zone, timestamp with time zone) RENAME TO bumble_bee;
ALTER FUNCTION rename_test__between_symmetric(timestamp with time zone, timestamp with time zone) RENAME TO bumble_bee;
ALTER FUNCTION rename_test__from_to(timestamp with time zone, timestamp with time zone) RENAME TO bumble_bee;
SELECT periods.drop_system_versioning('rename_test', purge => true);

DROP TABLE rename_test;

/* The infinity check compares with a timestamp with time zone, whatever the type of the period */
CREATE TABLE rename_date (id integer, s date, e date);
SELECT periods.add_system_time_period('rename_date', 's', 'e');
ALTER TABLE rename_date RENAME CONSTRAINT rename_date_e_infinity_check TO inf_check;
SELECT table_name, infinity_check_constraint FROM periods.system_time_periods;
DROP TABLE rename_date;
