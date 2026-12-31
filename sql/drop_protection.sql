/* Leave out CONTEXT, which has line numbers of our functions */
\set SHOW_CONTEXT never

/* Run tests as unprivileged user */
SET ROLE TO periods_unprivileged_user;

/* Make sure nobody drops the objects we keep track of in our catalogs. */

CREATE TABLE dp (
    id bigint,
    x boolean
);

/* system_time_periods */
SELECT periods.add_system_time_period('dp', excluded_column_names => ARRAY['x']);
ALTER TABLE dp DROP COLUMN x; -- fails
ALTER TABLE dp DROP COLUMN system_time_start; -- fails
ALTER TABLE dp DROP COLUMN system_time_end; -- fails
ALTER TABLE dp DROP CONSTRAINT dp_system_time_check; -- fails
ALTER TABLE dp DROP CONSTRAINT dp_system_time_end_infinity_check; -- fails
DROP TRIGGER dp_system_time_generated_always ON dp; -- fails
DROP TRIGGER dp_system_time_write_history ON dp; -- fails
DROP TRIGGER dp_truncate ON dp; -- fails

/* Something else with the same name doesn't help */
ALTER TABLE dp DROP COLUMN system_time_start, ADD CONSTRAINT dp_system_time_check CHECK (id > 0); -- fails
ALTER TABLE dp DROP CONSTRAINT dp_system_time_check, ADD CONSTRAINT dp_system_time_check CHECK (id > 0); -- fails

/* The same names in other tables aren't protected */
CREATE TABLE dp_other (x boolean, system_time_start date, CONSTRAINT dp_system_time_check CHECK (x));
ALTER TABLE dp_other DROP CONSTRAINT dp_system_time_check, DROP COLUMN x, DROP COLUMN system_time_start;

/* If a constraint is missing already, that matters neither to other commands nor when the period is dropped */
RESET ROLE;
SET event_triggers TO off;
ALTER TABLE dp DROP CONSTRAINT dp_system_time_check, DROP CONSTRAINT dp_system_time_end_infinity_check;
RESET event_triggers;
SET ROLE TO periods_unprivileged_user;
DROP TABLE dp_other;
ALTER TABLE dp RENAME COLUMN system_time_start TO other_name; -- fails, because we find a renamed column through the constraint
SELECT periods.drop_system_time_period('dp', purge => true);
SELECT periods.add_system_time_period('dp', excluded_column_names => ARRAY['x']);

/* system_versioning */
SELECT periods.add_system_versioning('dp');
-- Note: The history table is protected by the history view and the history
-- view is protected by the temporal functions.
DROP TABLE dp_history CASCADE;
DROP VIEW dp_with_history CASCADE;
DROP FUNCTION dp__as_of(timestamp with time zone);
DROP FUNCTION dp__between(timestamp with time zone,timestamp with time zone);
DROP FUNCTION dp__between_symmetric(timestamp with time zone,timestamp with time zone);
DROP FUNCTION dp__from_to(timestamp with time zone,timestamp with time zone);
SELECT periods.drop_system_versioning('dp', purge => true);

DROP TABLE dp;
