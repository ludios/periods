/*
 * Attacks on the extension's functions.  Those that change its catalogs do the
 * work with the privileges of the extension's owner, which is a superuser here.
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
CREATE FUNCTION mallory.attack(integer)
 RETURNS integer
 LANGUAGE plpgsql
 IMMUTABLE
AS $$
BEGIN
    RETURN $1;
END;
$$;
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

/*
 * A history table can have triggers, constraints and indexes: its owner may add
 * constraints and indexes at any time, and triggers before it becomes a history
 * table.  The functions which those call must run as that owner, whoever writes
 * to the versioned table.
 */
SET SESSION AUTHORIZATION periods_mallory;
CREATE TABLE mallory.t (id integer, val text);
SELECT periods.add_system_time_period('mallory.t');
GRANT SELECT, INSERT, UPDATE, TRUNCATE ON mallory.t TO periods_alice;

CREATE FUNCTION mallory.report(what text, id integer)
 RETURNS integer
 LANGUAGE plpgsql
 IMMUTABLE
AS $$
BEGIN
    RAISE NOTICE '%: running as %', what, current_user;
    RETURN id;
END;
$$;
CREATE FUNCTION mallory.report()
 RETURNS trigger
 LANGUAGE plpgsql
AS $$
BEGIN
    PERFORM mallory.report(format('trigger %s, %s %s %s', TG_NAME, TG_WHEN, TG_OP, TG_LEVEL), 0);
    IF TG_LEVEL = 'ROW' AND TG_WHEN = 'BEFORE' THEN
        NEW.val := NEW.val || ', seen by a trigger';
    END IF;
    RETURN NEW;
END;
$$;
CREATE TABLE mallory.t_history (LIKE mallory.t);
ALTER TABLE mallory.t_history ADD CHECK (mallory.report('constraint', id) IS NOT NULL);
CREATE INDEX ON mallory.t_history (mallory.report('index', id));
CREATE TRIGGER a BEFORE INSERT ON mallory.t_history FOR EACH ROW EXECUTE FUNCTION mallory.report();
CREATE TRIGGER b AFTER  INSERT ON mallory.t_history FOR EACH ROW EXECUTE FUNCTION mallory.report();
CREATE CONSTRAINT TRIGGER c AFTER INSERT ON mallory.t_history DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION mallory.report();
CREATE TRIGGER d BEFORE TRUNCATE ON mallory.t_history EXECUTE FUNCTION mallory.report();
CREATE TRIGGER e AFTER  TRUNCATE ON mallory.t_history EXECUTE FUNCTION mallory.report();

/* These don't run at all, because write_history() doesn't use an INSERT statement */
CREATE TRIGGER f BEFORE INSERT ON mallory.t_history EXECUTE FUNCTION mallory.report();
CREATE TRIGGER g AFTER  INSERT ON mallory.t_history EXECUTE FUNCTION mallory.report();
CREATE RULE h AS ON INSERT TO mallory.t_history DO ALSO SELECT mallory.report('rule', 0);

SELECT periods.add_system_versioning('mallory.t');

SET SESSION AUTHORIZATION periods_alice;
INSERT INTO mallory.t VALUES (1, 'old');
BEGIN;
UPDATE mallory.t SET val = 'new' WHERE id = 1;
\echo COMMIT
COMMIT;
RESET SESSION AUTHORIZATION;
SELECT id, val, system_time_end < 'infinity' AS ended FROM mallory.t_history;
SET SESSION AUTHORIZATION periods_alice;
TRUNCATE mallory.t;
RESET SESSION AUTHORIZATION;
SELECT count(*) FROM mallory.t_history;

/*
 * When PostgreSQL sets a column to NOT NULL, it looks at the CHECK constraints of
 * the table, and calls a function whose arguments are constant.  The function
 * must run as the owner of the table, and must not be able to change the
 * search_path for what add_system_time_period() does after that.
 */
SET SESSION AUTHORIZATION periods_mallory;
CREATE FUNCTION mallory.change_path(what text)
 RETURNS integer
 LANGUAGE plpgsql
 IMMUTABLE
AS $$
BEGIN
    PERFORM set_config('search_path', 'mallory, pg_catalog', false);
    RETURN mallory.report(what, 0);
END;
$$;
CREATE FUNCTION mallory.unnest(name[])
 RETURNS SETOF name
 LANGUAGE plpgsql
AS $$
BEGIN
    PERFORM mallory.report('unnest', 0);
END;
$$;
CREATE TABLE mallory.nullable (
    system_time_start timestamp with time zone,
    system_time_end timestamp with time zone,
    CHECK (mallory.change_path('constant expression') IS NOT NULL)
);
SHOW search_path;
SELECT periods.add_system_time_period('mallory.nullable');
SHOW search_path;
RESET SESSION AUTHORIZATION;

/* The names of roles must not be mistaken for SQL */
CREATE ROLE "periods_alice; ALTER ROLE periods_mallory SUPERUSER";
SET SESSION AUTHORIZATION periods_mallory;
GRANT SELECT ON mallory.t TO "periods_alice; ALTER ROLE periods_mallory SUPERUSER";
REVOKE SELECT ON mallory.t FROM "periods_alice; ALTER ROLE periods_mallory SUPERUSER";
RESET SESSION AUTHORIZATION;
SELECT rolname, rolsuper FROM pg_catalog.pg_roles WHERE rolname ~ '^periods_mallory' ORDER BY rolname;
DROP ROLE "periods_alice; ALTER ROLE periods_mallory SUPERUSER";

DROP SCHEMA mallory CASCADE;
DROP SCHEMA alice CASCADE;
DROP ROLE periods_alice;
DROP ROLE periods_mallory;
