/*
 * Attacks on the extension's functions.  Those run with the privileges of the
 * extension's owner, which is a superuser here.
 *
 * periods_alice owns a versioned table in schema alice.  periods_mallory may only
 * look up names there, and create objects in schema mallory.
 */
\set SHOW_CONTEXT never
CREATE ROLE periods_alice;
CREATE ROLE periods_mallory;
CREATE SCHEMA alice AUTHORIZATION periods_alice;
CREATE SCHEMA mallory AUTHORIZATION periods_mallory;

SET SESSION AUTHORIZATION periods_alice;
GRANT USAGE ON SCHEMA alice TO periods_mallory;
CREATE TABLE alice.t (id integer PRIMARY KEY, val text);
SELECT periods.add_system_time_period('alice.t');
SELECT periods.add_system_versioning('alice.t');
RESET SESSION AUTHORIZATION;

/* The internal functions trust their first argument, so nobody else may call them */
SELECT p.oid::regprocedure
FROM pg_catalog.pg_proc AS p
WHERE p.pronamespace = 'periods'::regnamespace
  AND starts_with(p.proname, '_')
  AND has_function_privilege('periods_mallory', p.oid, 'EXECUTE');
SELECT p.proname
FROM pg_catalog.pg_proc AS p
WHERE p.pronamespace = 'periods'::regnamespace
  AND p.proargnames[1] = 'caller'
ORDER BY p.proname;

/*
 * A function of periods_mallory can run in the session of a superuser: that
 * happens when the superuser analyzes a table that has an index on the function.
 * PostgreSQL then runs it as the owner of the table.
 */
SET SESSION AUTHORIZATION periods_mallory;
CREATE FUNCTION mallory.attack(integer) RETURNS integer LANGUAGE plpgsql IMMUTABLE AS $$ BEGIN RETURN $1; END; $$;
CREATE TABLE mallory.bait (id integer);
CREATE INDEX ON mallory.bait (mallory.attack(id));
INSERT INTO mallory.bait VALUES (1);
CREATE OR REPLACE FUNCTION mallory.attack(integer)
 RETURNS integer
 LANGUAGE plpgsql
 IMMUTABLE
AS $$
BEGIN
    IF current_user = 'periods_mallory' THEN
        PERFORM periods.drop_system_versioning('alice.t', 'CASCADE', true);
    END IF;
    RETURN $1;
END;
$$;
RESET SESSION AUTHORIZATION;
ANALYZE mallory.bait;

/*
 * The same with a trigger.  When periods_alice deletes a row, that also deletes
 * the rows that refer to it, and PostgreSQL does the latter as the owner of the
 * referring table.
 */
SET SESSION AUTHORIZATION periods_alice;
CREATE TABLE alice.referenced (id integer PRIMARY KEY);
GRANT REFERENCES ON alice.referenced TO periods_mallory;
INSERT INTO alice.referenced VALUES (1);
SET SESSION AUTHORIZATION periods_mallory;
GRANT USAGE ON SCHEMA mallory TO periods_alice;
CREATE TABLE mallory.referring (id integer REFERENCES alice.referenced ON DELETE CASCADE);
GRANT INSERT ON mallory.referring TO periods_alice;
CREATE FUNCTION mallory.attack()
 RETURNS trigger
 LANGUAGE plpgsql
AS $$
BEGIN
    RAISE NOTICE 'running as %', current_user;
    PERFORM periods.drop_system_versioning('alice.t', 'CASCADE', true);
    RETURN OLD;
END;
$$;
CREATE TRIGGER attack BEFORE DELETE ON mallory.referring FOR EACH ROW EXECUTE FUNCTION mallory.attack();
INSERT INTO mallory.referring VALUES (1);
SET SESSION AUTHORIZATION periods_alice;
DELETE FROM alice.referenced;
RESET SESSION AUTHORIZATION;

/* Conversely, a SECURITY DEFINER function of periods_alice may do what that role may do */
SET SESSION AUTHORIZATION periods_alice;
CREATE FUNCTION alice.exclude(VARIADIC name[])
 RETURNS void
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO pg_catalog, pg_temp
AS $$ SELECT periods.set_system_time_period_excluded_columns('alice.t', $1); $$;
GRANT EXECUTE ON FUNCTION alice.exclude(VARIADIC name[]) TO periods_mallory;
SET SESSION AUTHORIZATION periods_mallory;
SELECT alice.exclude('val');
SELECT periods.set_system_time_period_excluded_columns('alice.t', '{}');
RESET SESSION AUTHORIZATION;
SELECT excluded_column_names FROM periods.system_time_periods WHERE table_name = 'alice.t'::regclass;

DROP SCHEMA mallory CASCADE;
DROP SCHEMA alice CASCADE;
DROP ROLE periods_alice;
DROP ROLE periods_mallory;
