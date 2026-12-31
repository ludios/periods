/* Leave out CONTEXT, which has line numbers of our functions */
\set SHOW_CONTEXT never

/* Tests for access control on the history tables */

CREATE ROLE periods_acl_1;
CREATE ROLE periods_acl_2;
CREATE ROLE periods_acl_3;

/* OWNER */

-- We call this query several times, so make it a view for eaiser maintenance
CREATE VIEW show_owners AS
    SELECT c.relnamespace::regnamespace AS schema_name,
           c.relname AS object_name,
           CASE c.relkind
               WHEN 'r' THEN 'table'
               WHEN 'v' THEN 'view'
           END AS object_type,
           c.relowner::regrole AS owner
    FROM pg_class AS c
    WHERE c.relnamespace = 'public'::regnamespace
      AND c.relname = ANY (ARRAY['owner_test', 'owner_test_history', 'owner_test_with_history'])
    UNION ALL
    SELECT p.pronamespace, p.proname, 'function', p.proowner
    FROM pg_proc AS p
    WHERE p.pronamespace = 'public'::regnamespace
      AND p.proname = ANY (ARRAY['owner_test__as_of', 'owner_test__between', 'owner_test__between_symmetric', 'owner_test__from_to']);

CREATE TABLE owner_test (col text PRIMARY KEY);
ALTER TABLE owner_test OWNER TO periods_acl_1;
SELECT periods.add_system_time_period('owner_test');
SELECT periods.add_system_versioning('owner_test');
TABLE show_owners ORDER BY object_name;

-- This should change everything
ALTER TABLE owner_test OWNER TO periods_acl_2;
TABLE show_owners ORDER BY object_name;

-- These should change nothing
ALTER TABLE owner_test_history OWNER TO periods_acl_3;
ALTER VIEW owner_test_with_history OWNER TO periods_acl_3;
ALTER FUNCTION owner_test__as_of(timestamp with time zone) OWNER TO periods_acl_3;
ALTER FUNCTION owner_test__between(timestamp with time zone, timestamp with time zone) OWNER TO periods_acl_3;
ALTER FUNCTION owner_test__between_symmetric(timestamp with time zone, timestamp with time zone) OWNER TO periods_acl_3;
ALTER FUNCTION owner_test__from_to(timestamp with time zone, timestamp with time zone) OWNER TO periods_acl_3;
TABLE show_owners ORDER BY object_name;

-- This should put the owner back to the base table's owner
SELECT periods.drop_system_versioning('owner_test');
ALTER TABLE owner_test_history OWNER TO periods_acl_3;
TABLE show_owners ORDER BY object_name;
SELECT periods.add_system_versioning('owner_test');
TABLE show_owners ORDER BY object_name;

SELECT periods.drop_system_versioning('owner_test', drop_behavior => 'CASCADE', purge => true);
DROP TABLE owner_test CASCADE;
DROP VIEW show_owners;

/* History ACL */

-- We call this query several times, so make it a view for eaiser maintenance
CREATE VIEW show_acls AS
    SELECT row_number() OVER (ORDER BY array_position(ARRAY['table', 'view', 'function'], object_type),
                                       schema_name, object_name, grantee, privilege_type) AS sort_order,
           *
    FROM (
        SELECT c.relnamespace::regnamespace AS schema_name,
               c.relname AS object_name,
               CASE c.relkind
                   WHEN 'r' THEN 'table'
                   WHEN 'v' THEN 'view'
               END AS object_type,
               acl.grantee::regrole::text AS grantee,
               acl.privilege_type
        FROM pg_class AS c
        CROSS JOIN LATERAL aclexplode(COALESCE(c.relacl, acldefault('r', c.relowner))) AS acl
        WHERE c.relname IN ('histacl', 'histacl_history', 'histacl_with_history')

        UNION ALL

        SELECT p.pronamespace::regnamespace,
               p.proname,
               'function',
               acl.grantee::regrole::text,
               acl.privilege_type
        FROM pg_proc AS p
        CROSS JOIN LATERAL aclexplode(COALESCE(p.proacl, acldefault('f', p.proowner))) AS acl
        WHERE p.proname IN ('histacl__as_of', 'histacl__between', 'histacl__between_symmetric', 'histacl__from_to')
    ) AS _;

CREATE TABLE histacl (col text);
ALTER TABLE histacl OWNER TO periods_acl_1;
SELECT periods.add_system_time_period('histacl');
SELECT periods.add_system_versioning('histacl');
TABLE show_acls ORDER BY sort_order;

-- Disconnect, add some privs to the history table, and reconnect
SELECT periods.drop_system_versioning('histacl');
GRANT ALL ON TABLE histacl_history TO periods_acl_3;
TABLE show_acls ORDER BY sort_order;
SELECT periods.add_system_versioning('histacl');
TABLE show_acls ORDER BY sort_order;

-- These next 6 blocks should fail
GRANT ALL ON TABLE histacl_history TO periods_acl_3; -- fail
GRANT SELECT ON TABLE histacl_history TO periods_acl_3; -- fail
REVOKE ALL ON TABLE histacl_history FROM periods_acl_1; -- fail
TABLE show_acls ORDER BY sort_order;

GRANT ALL ON TABLE histacl_with_history TO periods_acl_3; -- fail
GRANT SELECT ON TABLE histacl_with_history TO periods_acl_3; -- fail
REVOKE ALL ON TABLE histacl_with_history FROM periods_acl_1; -- fail
TABLE show_acls ORDER BY sort_order;

GRANT ALL ON FUNCTION histacl__as_of(timestamp with time zone) TO periods_acl_3; -- fail
GRANT EXECUTE ON FUNCTION histacl__as_of(timestamp with time zone) TO periods_acl_3; -- fail
REVOKE ALL ON FUNCTION histacl__as_of(timestamp with time zone) FROM periods_acl_1; -- fail
TABLE show_acls ORDER BY sort_order;

GRANT ALL ON FUNCTION histacl__between(timestamp with time zone, timestamp with time zone) TO periods_acl_3; -- fail
GRANT EXECUTE ON FUNCTION histacl__between(timestamp with time zone, timestamp with time zone) TO periods_acl_3; -- fail
REVOKE ALL ON FUNCTION histacl__between(timestamp with time zone, timestamp with time zone) FROM periods_acl_1; -- fail
TABLE show_acls ORDER BY sort_order;

GRANT ALL ON FUNCTION histacl__between_symmetric(timestamp with time zone, timestamp with time zone) TO periods_acl_3; -- fail
GRANT EXECUTE ON FUNCTION histacl__between_symmetric(timestamp with time zone, timestamp with time zone) TO periods_acl_3; -- fail
REVOKE ALL ON FUNCTION histacl__between_symmetric(timestamp with time zone, timestamp with time zone) FROM periods_acl_1; -- fail
TABLE show_acls ORDER BY sort_order;

GRANT ALL ON FUNCTION histacl__from_to(timestamp with time zone, timestamp with time zone) TO periods_acl_3; -- fail
GRANT EXECUTE ON FUNCTION histacl__from_to(timestamp with time zone, timestamp with time zone) TO periods_acl_3; -- fail
REVOKE ALL ON FUNCTION histacl__from_to(timestamp with time zone, timestamp with time zone) FROM periods_acl_1; -- fail
TABLE show_acls ORDER BY sort_order;

-- This one should work and propagate
GRANT ALL ON TABLE histacl TO periods_acl_2;
TABLE show_acls ORDER BY sort_order;
REVOKE SELECT ON TABLE histacl FROM periods_acl_2;
TABLE show_acls ORDER BY sort_order;

SELECT periods.drop_system_versioning('histacl', drop_behavior => 'CASCADE', purge => true);
DROP TABLE histacl CASCADE;
DROP VIEW show_acls;

/* Who can modify the history table? */

CREATE TABLE retention (value integer);
ALTER TABLE retention OWNER TO periods_acl_1;
REVOKE ALL ON TABLE retention FROM PUBLIC;
GRANT ALL ON TABLE retention TO periods_acl_2;
GRANT SELECT ON TABLE retention TO periods_acl_3;
SELECT periods.add_system_time_period('retention');
SELECT periods.add_system_versioning('retention');

INSERT INTO retention (value) VALUES (1);
UPDATE retention SET value = 2;

SET ROLE TO periods_acl_3;
DELETE FROM retention_history; -- fail
SET ROLE TO periods_acl_2;
DELETE FROM retention_history; -- fail
SET ROLE TO periods_acl_1;
DELETE FROM retention_history; -- fail

-- test what the docs say to do
BEGIN;
SELECT periods.drop_system_versioning('retention');
GRANT DELETE ON TABLE retention_history TO CURRENT_USER;
DELETE FROM retention_history;
SELECT periods.add_system_versioning('retention');
COMMIT;

-- superuser can do anything
RESET ROLE;
DELETE FROM retention_history;

SELECT periods.drop_system_versioning('retention', drop_behavior => 'CASCADE', purge => true);
DROP TABLE retention CASCADE;

/* The history objects have the same readers as the table, however those got the privilege */

CREATE ROLE "periods acl, 4";
CREATE ROLE periods_acl_superuser SUPERUSER;
CREATE TABLE readers (value integer);
CREATE TABLE unrelated (value integer);
SELECT periods.add_system_time_period('readers');
SELECT periods.add_system_versioning('readers');

CREATE FUNCTION show_readers(OUT object_name name, OUT readers text)
 RETURNS SETOF record
 LANGUAGE sql
AS $$
    SELECT o.name, string_agg(CASE acl.grantee WHEN 0 THEN 'PUBLIC' ELSE acl.grantee::regrole::text END || ' ' || acl.privilege_type, ', ' ORDER BY acl.grantee::regrole::text, acl.privilege_type)
    FROM (
        SELECT c.relname, c.relacl FROM pg_class AS c WHERE c.oid IN ('readers'::regclass, 'readers_history'::regclass, 'readers_with_history'::regclass)
        UNION ALL
        SELECT format('%s (%s)', c.relname, a.attname), a.attacl
        FROM pg_class AS c
        JOIN pg_attribute AS a ON a.attrelid = c.oid
        WHERE c.oid IN ('readers'::regclass, 'readers_history'::regclass, 'readers_with_history'::regclass)
        UNION ALL
        SELECT p.proname, p.proacl FROM pg_proc AS p WHERE p.oid = 'readers__as_of'::regproc
    ) AS o (name, acl)
    CROSS JOIN LATERAL aclexplode(o.acl) AS acl
    WHERE acl.grantee <> (SELECT c.relowner FROM pg_class AS c WHERE c.oid = 'readers'::regclass)
    GROUP BY o.name
    ORDER BY o.name COLLATE "C";
$$;

-- A name that needs quotes, and roles that can read the history already
GRANT SELECT ON TABLE readers TO "periods acl, 4", periods_acl_superuser, PUBLIC;
GRANT SELECT ON TABLE readers TO periods_acl_1;
SELECT * FROM show_readers();
GRANT SELECT ON TABLE unrelated TO periods_acl_1;
REVOKE SELECT ON TABLE unrelated FROM periods_acl_1;
REVOKE SELECT ON TABLE readers FROM PUBLIC;
SELECT * FROM show_readers();

-- A role that loses a privilege with it, but not through REVOKE
DROP OWNED BY periods_acl_superuser;
SELECT * FROM show_readers();

-- A role that passes on the privilege.  It can do that only with the table
GRANT SELECT ON TABLE readers_history TO periods_acl_1 WITH GRANT OPTION; -- fail
GRANT SELECT ON TABLE readers TO periods_acl_1 WITH GRANT OPTION;
SET ROLE TO periods_acl_1;
GRANT SELECT ON TABLE readers TO periods_acl_2;
RESET ROLE;
SELECT * FROM show_readers();
REVOKE SELECT ON TABLE readers FROM periods_acl_1 CASCADE;
SELECT * FROM show_readers();

-- A role that may read only one of the columns
GRANT SELECT (value) ON TABLE readers TO periods_acl_2;
SELECT * FROM show_readers();
SET ROLE TO periods_acl_2;
SELECT value FROM readers_with_history;
SELECT value, system_time_start FROM readers_with_history; -- fail
RESET ROLE;
GRANT SELECT (system_time_start) ON TABLE readers_history TO periods_acl_2; -- fail
GRANT UPDATE (value) ON TABLE readers_history TO periods_acl_2; -- fail
REVOKE SELECT (value) ON TABLE readers_with_history FROM periods_acl_2; -- fail
REVOKE SELECT (value) ON TABLE readers FROM periods_acl_2;
SELECT * FROM show_readers();

-- Differences that arose without event triggers don't matter to a command on another table, which removes them
SET event_triggers TO off;
GRANT INSERT, SELECT ON TABLE readers_history TO periods_acl_1;
GRANT INSERT (value), SELECT (value) ON TABLE readers_history TO periods_acl_1;
REVOKE EXECUTE ON FUNCTION readers__as_of(timestamp with time zone) FROM "periods acl, 4";
RESET event_triggers;
SELECT * FROM show_readers();
GRANT SELECT ON TABLE unrelated TO periods_acl_1;
SELECT * FROM show_readers();

-- While a dump is being restored, each history object gets its privileges from the dump
SET check_function_bodies TO off;
SET row_security TO off;
GRANT SELECT ON TABLE readers_history TO periods_acl_2;
SELECT * FROM show_readers();
GRANT SELECT ON TABLE readers TO periods_acl_2;
GRANT SELECT ON TABLE readers_with_history TO periods_acl_2;
GRANT EXECUTE ON FUNCTION readers__as_of(timestamp with time zone) TO periods_acl_2;
SELECT * FROM show_readers();
RESET row_security;
RESET check_function_bodies;

SELECT periods.drop_system_versioning('readers', drop_behavior => 'CASCADE', purge => true);
DROP FUNCTION show_readers();
DROP TABLE readers, unrelated;
DROP ROLE "periods acl, 4";
DROP ROLE periods_acl_superuser;

/* Row-level security hides rows of the history, too */

CREATE TABLE rls (id integer, reader name);
SELECT periods.add_system_time_period('rls');
SELECT periods.add_system_versioning('rls');
GRANT SELECT ON TABLE rls TO periods_acl_1, periods_acl_2;
INSERT INTO rls VALUES (1, 'periods_acl_1'), (2, 'periods_acl_2');
UPDATE rls SET id = id + 10;
CREATE POLICY own_rows ON rls USING (reader = current_user);
ALTER TABLE rls ENABLE ROW LEVEL SECURITY;
SET ROLE TO periods_acl_1;
SELECT id, reader FROM rls_with_history ORDER BY id;
SELECT id, reader FROM rls_history ORDER BY id;
SELECT id, reader FROM rls__as_of(now()) ORDER BY id;
RESET ROLE;
CREATE POLICY own_rows ON rls_history USING (reader = current_user);
SET ROLE TO periods_acl_1;
SELECT id, reader FROM rls_with_history ORDER BY id;
SELECT id, reader FROM rls_history ORDER BY id;
RESET ROLE;

-- The policies don't keep the extension from writing history
ALTER TABLE rls OWNER TO periods_acl_3;
ALTER TABLE rls FORCE ROW LEVEL SECURITY;
GRANT UPDATE ON TABLE rls TO periods_acl_1;
SET ROLE TO periods_acl_1;
UPDATE rls SET id = id + 100;
SELECT id, reader FROM rls_with_history ORDER BY id;
SET ROLE TO periods_acl_3;
SELECT id, reader FROM rls_with_history ORDER BY id;
RESET ROLE;
SELECT id, reader FROM rls_with_history ORDER BY id;

-- The view is a new one after this, and the history table keeps its policies
SELECT periods.drop_system_versioning('rls');
SELECT periods.add_system_versioning('rls');
SET ROLE TO periods_acl_1;
SELECT id, reader FROM rls_with_history ORDER BY id;
RESET ROLE;
SELECT periods.drop_system_versioning('rls', drop_behavior => 'CASCADE', purge => true);
DROP TABLE rls;

-- Without row-level security, a role can still use the history through a view of another role
CREATE TABLE no_rls (id integer);
SELECT periods.add_system_time_period('no_rls');
SELECT periods.add_system_versioning('no_rls');
CREATE VIEW no_rls_ids AS SELECT id FROM no_rls_with_history;
GRANT SELECT ON TABLE no_rls_ids TO periods_acl_1;
SET ROLE TO periods_acl_1;
SELECT id FROM no_rls_ids;
RESET ROLE;
DROP VIEW no_rls_ids;

-- Row-level security of the history table alone applies in the view and the functions, too
GRANT SELECT ON TABLE no_rls TO periods_acl_1;
INSERT INTO no_rls VALUES (1);
UPDATE no_rls SET id = 2;
ALTER TABLE no_rls_history ENABLE ROW LEVEL SECURITY;
SET ROLE TO periods_acl_1;
SELECT id FROM no_rls_with_history;
SELECT id FROM no_rls__between('-infinity', 'infinity');
RESET ROLE;
SELECT periods.drop_system_versioning('no_rls', drop_behavior => 'CASCADE', purge => true);
DROP TABLE no_rls;

/* Clean up */

DROP ROLE periods_acl_1;
DROP ROLE periods_acl_2;
DROP ROLE periods_acl_3;
