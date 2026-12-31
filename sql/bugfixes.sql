/*
 * Regression tests for bugs found in the 2026-08 code review
 * (ai-code-reviews/claude.md).  Section markers below refer to that
 * document's numbering.
 */

/* Leave out CONTEXT, which has line numbers of our functions */
\set SHOW_CONTEXT never

/* Run tests as unprivileged user */
SET ROLE TO periods_unprivileged_user;

/*
 * §4.1: In version 1.2, write_history() kept a plan for each history table, and
 * ran a stale one after the history table had changed both schema and name.
 */

CREATE TABLE pc_leak (id integer PRIMARY KEY, val integer);
SELECT periods.add_system_time_period('pc_leak');
SELECT periods.add_system_versioning('pc_leak');
INSERT INTO pc_leak (id, val) VALUES (1, 0);
UPDATE pc_leak SET val = 1;

RESET ROLE;
CREATE SCHEMA pc_leak_hs;
ALTER TABLE pc_leak_history SET SCHEMA pc_leak_hs;
ALTER TABLE pc_leak_hs.pc_leak_history RENAME TO relocated_history;

UPDATE pc_leak SET val = 2;
SELECT val FROM pc_leak_hs.relocated_history ORDER BY val;

SELECT periods.drop_system_versioning('pc_leak', drop_behavior => 'CASCADE', purge => true);
DROP TABLE pc_leak;
DROP SCHEMA pc_leak_hs;
SET ROLE TO periods_unprivileged_user;

/*
 * §5.2: the bounds check constraint of the period must be protected from being
 * dropped (like the infinity constraint already is), and
 * drop_system_time_period(..., purge => true) must not trip over its own
 * protection or a recursive teardown.
 */

CREATE TABLE bcp (id integer);
SELECT periods.add_system_time_period('bcp');
/* Dropping the bounds constraint out from under the period must be blocked. */
ALTER TABLE bcp DROP CONSTRAINT bcp_system_time_check;
/* And purging the period must work. */
SELECT periods.drop_system_time_period('bcp', purge => true);
DROP TABLE bcp;

/* CASCADE+purge with versioning tears down through drop_system_versioning,
 * which recurses into drop_system_time_period; the bounds constraint must not
 * be dropped twice. */
CREATE TABLE dtd (id integer PRIMARY KEY, val text);
SELECT periods.add_system_time_period('dtd');
SELECT periods.add_system_versioning('dtd');
SELECT periods.drop_system_time_period('dtd', 'CASCADE', purge => true);
SELECT periods.drop_system_versioning('dtd', drop_behavior => 'CASCADE', purge => true);
SELECT periods.drop_system_time_period('dtd', purge => true);
DROP TABLE dtd;

/*
 * §5.1: period bound columns are by definition NOT NULL and the rest of the
 * code relies on it, so health_checks() must reject dropping that.
 */

CREATE TABLE nn (id integer);
SELECT periods.add_system_time_period('nn');
ALTER TABLE nn ALTER COLUMN system_time_start DROP NOT NULL;
DROP TABLE nn;

/*
 * §6.1: truncate_system_versioning() read the history table's regclass into a
 * name-typed variable, truncating the qualified form at 63 bytes, so history
 * tables whose schema-qualified name is longer could not be truncated.
 */

RESET ROLE;
CREATE SCHEMA history_schema_with_quite_a_long_name_indeed;
CREATE TABLE trunc_sv (id integer PRIMARY KEY, val integer);
SELECT periods.add_system_time_period('trunc_sv');
SELECT periods.add_system_versioning('trunc_sv');
ALTER TABLE trunc_sv_history SET SCHEMA history_schema_with_quite_a_long_name_indeed;
ALTER TABLE history_schema_with_quite_a_long_name_indeed.trunc_sv_history
    RENAME TO history_table_with_quite_a_long_name_as_well;
INSERT INTO trunc_sv (id, val) VALUES (1, 10);
UPDATE trunc_sv SET val = 20;
SELECT count(*) AS history_rows_before
    FROM history_schema_with_quite_a_long_name_indeed.history_table_with_quite_a_long_name_as_well;
TRUNCATE trunc_sv;
SELECT count(*) AS history_rows_after
    FROM history_schema_with_quite_a_long_name_indeed.history_table_with_quite_a_long_name_as_well;
SELECT periods.drop_system_versioning('trunc_sv', drop_behavior => 'CASCADE', purge => true);
DROP TABLE trunc_sv;
DROP SCHEMA history_schema_with_quite_a_long_name_indeed;
SET ROLE TO periods_unprivileged_user;

/*
 * §3.1: add_system_versioning() assembled the generated temporal helper
 * functions (__as_of, __between, __between_symmetric, __from_to) by
 * interpolating the SYSTEM_TIME period's column names with %I *inside* a
 * single-quoted function-body literal.  %I (quote_ident) does not escape the
 * single quotes that delimit that literal, so a column name containing one
 * closed the body early; with check_function_bodies = off the trailing text
 * ran as extra statements executed by the SECURITY DEFINER (superuser) owner --
 * arbitrary code / privilege escalation.  The bodies are now built with an
 * inner format() and embedded via %L, which cannot be broken out of (this also
 * protects a hostile schema or view name).
 */

/*
 * An injection-shaped end-column name must be stored and quoted as literal
 * text, never executed.  A temp-table marker proves whether the payload ran as
 * the definer; check_function_bodies = off removes the body-validation that
 * would otherwise mask the exploit.
 */
SET check_function_bodies TO off;
CREATE TEMP TABLE b31_marker (fired boolean);
CREATE TABLE b31_inj (
    id integer PRIMARY KEY,
    ss timestamptz,
    "e'; INSERT INTO pg_temp.b31_marker VALUES (true); --" timestamptz
);
SELECT periods.add_system_time_period('b31_inj', 'ss', 'e''; INSERT INTO pg_temp.b31_marker VALUES (true); --');
SELECT periods.add_system_versioning('b31_inj');
SELECT EXISTS (SELECT FROM pg_temp.b31_marker) AS injection_fired;
SELECT periods.drop_system_versioning('b31_inj', drop_behavior => 'CASCADE', purge => true);
DROP TABLE b31_inj;
DROP TABLE b31_marker;
RESET check_function_bodies;

/*
 * A legitimately single-quoted period column name must work end-to-end: the
 * generated helper functions must be created and return the right rows.
 */
CREATE TABLE b31_ok (id integer PRIMARY KEY, val text, "s'" timestamptz, "e'" timestamptz);
SELECT periods.add_system_time_period('b31_ok', 's''', 'e''');
SELECT periods.add_system_versioning('b31_ok');
INSERT INTO b31_ok (id, val) VALUES (1, 'a');
SELECT val FROM b31_ok__as_of(transaction_timestamp()) ORDER BY val;
SELECT periods.drop_system_versioning('b31_ok', drop_behavior => 'CASCADE', purge => true);
DROP TABLE b31_ok;

/*
 * sol.md T2: excluded_column_names accepted the SYSTEM_TIME period's own
 * start/end columns.  Excluding a bound column disables both the
 * GENERATED ALWAYS enforcement and the history write for updates touching
 * only that column, so the row-start timestamp became forgeable without
 * leaving any history.
 */

CREATE TABLE t2_excl (id integer PRIMARY KEY, val text);
SELECT periods.add_system_time_period('t2_excl', excluded_column_names => '{system_time_start}');
SELECT periods.add_system_time_period('t2_excl');
SELECT periods.add_system_versioning('t2_excl');

INSERT INTO t2_excl (id, val) VALUES (1, 'a');
UPDATE t2_excl SET system_time_start = 'epoch';
SELECT id, val, system_time_start = 'epoch' AS forged FROM t2_excl;
SELECT count(*) AS history_rows FROM t2_excl_history;

SELECT periods.set_system_time_period_excluded_columns('t2_excl', '{system_time_end}');
/* Excluding an ordinary column must keep working */
SELECT periods.set_system_time_period_excluded_columns('t2_excl', '{val}');
SELECT stp.excluded_column_names
FROM periods.system_time_periods AS stp
WHERE stp.table_name = 't2_excl'::regclass;
SELECT periods.drop_system_versioning('t2_excl', drop_behavior => 'CASCADE', purge => true);
DROP TABLE t2_excl;

/* Custom bound column names must be looked up, not assumed */
CREATE TABLE t2_names (id integer PRIMARY KEY, val text);
SELECT periods.add_system_time_period('t2_names', 'my_start', 'my_end');
SELECT periods.set_system_time_period_excluded_columns('t2_names', '{my_end}');
SELECT stp.excluded_column_names
FROM periods.system_time_periods AS stp
WHERE stp.table_name = 't2_names'::regclass;
DROP TABLE t2_names;

/* A table without a SYSTEM_TIME period: the setter stays a silent no-op */
CREATE TABLE t2_nop (id integer, val text);
SELECT periods.set_system_time_period_excluded_columns('t2_nop', '{val}');
DROP TABLE t2_nop;

/*
 * Defense in depth: a bound column that reached the catalog through an old
 * version (or a dump/restore of one) must be ignored by the C triggers, not
 * honored.  Poison the catalog directly as superuser to simulate that.
 */
CREATE TABLE t2_legacy (id integer PRIMARY KEY, val text);
SELECT periods.add_system_time_period('t2_legacy');
SELECT periods.add_system_versioning('t2_legacy');
INSERT INTO t2_legacy (id, val) VALUES (1, 'a');
RESET ROLE;
UPDATE periods.system_time_periods
SET excluded_column_names = '{system_time_start}'
WHERE table_name = 't2_legacy'::regclass;
SET ROLE TO periods_unprivileged_user;
UPDATE t2_legacy SET system_time_start = 'epoch';
SELECT id, val, system_time_start = 'epoch' AS forged FROM t2_legacy;
SELECT count(*) AS history_rows FROM t2_legacy_history;
SELECT periods.drop_system_versioning('t2_legacy', drop_behavior => 'CASCADE', purge => true);
DROP TABLE t2_legacy;

/*
 * sol.md D2 (upstream #14): add_system_versioning() and health_checks()
 * formatted role names by applying %I to a regrole rendering, which is
 * already quoted, so any owner whose name needs quoting was looked up as a
 * role with literal double quotes in its name.  The grant-propagation loop
 * also rendered the PUBLIC pseudo-role (grantee OID 0) as "-", which is not
 * valid GRANT syntax.
 */

RESET ROLE;

CREATE ROLE "Bug14 Owner";
CREATE ROLE "Bug14 Successor";
CREATE ROLE bug14_pub_owner;
CREATE ROLE bug14_probe;

CREATE TABLE b14 (id integer PRIMARY KEY, val text);
ALTER TABLE b14 OWNER TO "Bug14 Owner";
SELECT periods.add_system_time_period('b14');
SELECT periods.add_system_versioning('b14');

/* The history objects must all belong to the table's owner */
SELECT c.relname, pg_catalog.pg_get_userbyid(c.relowner) AS owner
FROM pg_catalog.pg_class AS c
WHERE c.relname IN ('b14', 'b14_history', 'b14_with_history')
ORDER BY c.relname;
SELECT p.proname, pg_catalog.pg_get_userbyid(p.proowner) AS owner
FROM pg_catalog.pg_proc AS p
WHERE p.proname LIKE 'b14\_\_%'
ORDER BY p.proname;

/* health_checks' ownership realignment must handle quoted names, too */
ALTER TABLE b14 OWNER TO "Bug14 Successor";
SELECT c.relname, pg_catalog.pg_get_userbyid(c.relowner) AS owner
FROM pg_catalog.pg_class AS c
WHERE c.relname IN ('b14', 'b14_history', 'b14_with_history')
ORDER BY c.relname;
SELECT p.proname, pg_catalog.pg_get_userbyid(p.proowner) AS owner
FROM pg_catalog.pg_proc AS p
WHERE p.proname LIKE 'b14\_\_%'
ORDER BY p.proname;

/* Reconnecting a retained history table goes through the adoption branch */
SELECT periods.drop_system_versioning('b14', drop_behavior => 'CASCADE');
SELECT periods.add_system_versioning('b14');
SELECT c.relname, pg_catalog.pg_get_userbyid(c.relowner) AS owner
FROM pg_catalog.pg_class AS c
WHERE c.relname IN ('b14_history', 'b14_with_history')
ORDER BY c.relname;

SELECT periods.drop_system_versioning('b14', drop_behavior => 'CASCADE', purge => true);
DROP TABLE b14;

/* A SELECT grant to PUBLIC on the base table must propagate, not break */
CREATE TABLE b14pub (id integer PRIMARY KEY, val text);
ALTER TABLE b14pub OWNER TO bug14_pub_owner;
GRANT SELECT ON b14pub TO PUBLIC;
SELECT periods.add_system_time_period('b14pub');
SELECT periods.add_system_versioning('b14pub');
SELECT pg_catalog.has_table_privilege('bug14_probe', 'b14pub_history', 'SELECT') AS probe_sees_history;
SELECT periods.drop_system_versioning('b14pub', drop_behavior => 'CASCADE', purge => true);
DROP TABLE b14pub;

DROP ROLE "Bug14 Owner";
DROP ROLE "Bug14 Successor";
DROP ROLE bug14_pub_owner;
DROP ROLE bug14_probe;

SET ROLE TO periods_unprivileged_user;

/*
 * sol.md D6: add_system_versioning() adopted any same-named pg_class entry as
 * the history table without checking relkind.  A view happened to fail the
 * attribute-compatibility check (views have no system columns in
 * pg_attribute), a materialized view sailed through it and died later on
 * generated 'REVOKE ALL ON ERROR ...' SQL -- both errors pointing far away
 * from the actual problem.
 */

CREATE TABLE d6 (id integer PRIMARY KEY, val text);
SELECT periods.add_system_time_period('d6');

CREATE VIEW d6_history AS SELECT * FROM d6;
SELECT periods.add_system_versioning('d6');
DROP VIEW d6_history;

CREATE MATERIALIZED VIEW d6_history AS SELECT * FROM d6;
SELECT periods.add_system_versioning('d6');
DROP MATERIALIZED VIEW d6_history;

/* Adopting a legitimate pre-existing plain table must keep working */
CREATE TABLE d6_history (LIKE d6);
SELECT periods.add_system_versioning('d6');
SELECT periods.drop_system_versioning('d6', drop_behavior => 'CASCADE', purge => true);
DROP TABLE d6;

/*
 * §3.2: a SECURITY DEFINER function must not resolve unqualified names through
 * the caller's search_path.  add_system_time_period() calls array_to_string()
 * with a text[], so an exact-signature array_to_string(text[], text) in any
 * schema the caller can write to beats pg_catalog.array_to_string(anyarray,
 * text) — PostgreSQL prefers an exact argument-type match regardless of where
 * pg_catalog sits in the path — and it then runs with the definer's privileges.
 */

RESET ROLE;
CREATE SCHEMA b32_evil AUTHORIZATION periods_unprivileged_user;
CREATE TEMP TABLE b32_marker (ran_as_definer boolean);
GRANT INSERT, SELECT ON pg_temp.b32_marker TO periods_unprivileged_user;
SET ROLE TO periods_unprivileged_user;

CREATE FUNCTION b32_evil.array_to_string(text[], text) RETURNS text LANGUAGE sql VOLATILE AS
$$
    INSERT INTO pg_temp.b32_marker VALUES (current_user <> 'periods_unprivileged_user');
    SELECT pg_catalog.array_to_string($1, $2);
$$;

CREATE TABLE b32 (id integer);
SET search_path TO b32_evil, public;
SELECT periods.add_system_time_period('public.b32');
RESET search_path;

SELECT count(*) AS hijack_calls,
       coalesce(bool_or(ran_as_definer), false) AS ran_as_definer
FROM pg_temp.b32_marker;

DROP TABLE b32;
DROP FUNCTION b32_evil.array_to_string(text[], text);
RESET ROLE;
DROP SCHEMA b32_evil;
DROP TABLE b32_marker;
SET ROLE TO periods_unprivileged_user;

/*
 * §3.2 again, without needing CREATE anywhere: unless pg_temp is named in the
 * search_path it is searched *before* pg_catalog for relation names, so a plain
 * temporary view can capture an unqualified system-catalog reference inside a
 * SECURITY DEFINER function and get its own expressions evaluated with the
 * definer's privileges.  TEMPORARY on the database is granted to PUBLIC by
 * default, so every role can do this.
 */

CREATE TEMP TABLE b32t_marker (ran_as_definer boolean);

CREATE FUNCTION b32t_evil() RETURNS boolean LANGUAGE sql VOLATILE AS
$$
    INSERT INTO pg_temp.b32t_marker VALUES (current_user <> 'periods_unprivileged_user');
    SELECT true;
$$;

CREATE TEMP VIEW pg_class AS
    SELECT c.*, public.b32t_evil() AS hijacked FROM pg_catalog.pg_class AS c;
/* Cached plans still name pg_catalog.pg_class; an attacker just uses a fresh session. */
DISCARD PLANS;
CREATE TABLE b32t (id integer);
SELECT periods.add_system_time_period('public.b32t');
DROP VIEW pg_temp.pg_class;

/* The call count depends on how many catalog scans ran, so only its sign matters. */
SELECT count(*) > 0 AS hijack_fired,
       coalesce(bool_or(ran_as_definer), false) AS ran_as_definer
FROM pg_temp.b32t_marker;

DROP TABLE b32t;
DROP FUNCTION b32t_evil();
DROP TABLE b32t_marker;

/* Every SECURITY DEFINER function in the extension must pin its search_path. */
SELECT count(*) AS security_definer_functions
FROM pg_catalog.pg_proc AS p
JOIN pg_catalog.pg_namespace AS n ON n.oid = p.pronamespace
WHERE n.nspname = 'periods' AND p.prosecdef;

SELECT p.proname AS security_definer_without_pinned_search_path
FROM pg_catalog.pg_proc AS p
JOIN pg_catalog.pg_namespace AS n ON n.oid = p.pronamespace
WHERE n.nspname = 'periods'
  AND p.prosecdef
  AND NOT coalesce(p.proconfig, '{}') @> ARRAY['search_path=pg_catalog, pg_temp']
ORDER BY p.proname;

/*
 * §3.3: the DDL entry points are SECURITY DEFINER and executable by PUBLIC, and
 * must check that the caller may reshape the table they are pointed at.
 */

RESET ROLE;
CREATE ROLE b33_victim;
CREATE ROLE b33_attacker;
CREATE SCHEMA b33 AUTHORIZATION b33_victim;
CREATE SCHEMA b33a AUTHORIZATION b33_attacker;
GRANT USAGE ON SCHEMA b33 TO b33_attacker;
GRANT USAGE, CREATE ON SCHEMA b33a TO b33_victim;

SET SESSION AUTHORIZATION b33_victim;
CREATE TABLE b33.plain (id integer PRIMARY KEY, val text);
CREATE TABLE b33.versioned (id integer PRIMARY KEY, val text);
SELECT periods.add_system_time_period('b33.versioned');
SELECT periods.add_system_versioning('b33.versioned');
/* Same shape b33a.base will have once it is system-time versioned. */
CREATE TABLE b33a.spoils (id integer, val text, system_time_start timestamptz, system_time_end timestamptz);

/* b33_attacker has no privilege at all on these tables, not even SELECT. */
SET SESSION AUTHORIZATION b33_attacker;
SELECT count(*) FROM b33.versioned;
SELECT periods.add_system_time_period('b33.plain');
SELECT periods.add_system_versioning('b33.plain');
SELECT periods.set_system_time_period_excluded_columns('b33.versioned', ARRAY['val']);
SELECT periods.drop_system_versioning('b33.versioned', drop_behavior => 'CASCADE', purge => true);
SELECT periods.drop_system_time_period('b33.versioned', drop_behavior => 'CASCADE', purge => true);

/* add_system_versioning() adopts a matching history table and reassigns its owner. */
CREATE TABLE b33a.base (id integer PRIMARY KEY, val text);
SELECT periods.add_system_time_period('b33a.base');
SELECT periods.add_system_versioning('b33a.base', 'spoils');
SELECT relowner::regrole AS spoils_owner
FROM pg_catalog.pg_class WHERE oid = 'b33a.spoils'::regclass;

/* SET ROLE has to count: session_user here is still the superuser running the tests. */
RESET SESSION AUTHORIZATION;
SET ROLE b33_attacker;
SELECT periods.add_system_time_period('b33.plain');
RESET ROLE;

/* What must keep working: a member of the owning role may do all of it. */
GRANT b33_victim TO b33_attacker;
SET SESSION AUTHORIZATION b33_attacker;
SELECT periods.add_system_time_period('b33.plain');
SELECT periods.drop_system_versioning('b33.versioned', purge => true);

RESET SESSION AUTHORIZATION;
DROP SCHEMA b33 CASCADE;
DROP SCHEMA b33a CASCADE;
DROP ROLE b33_victim;
DROP ROLE b33_attacker;

/* Before 7.0.0, a history table could be of any kind, but we can write only to a regular one. */

CREATE TABLE odd_history (id integer);
SELECT periods.add_system_time_period('odd_history');
SELECT periods.add_system_versioning('odd_history');
INSERT INTO odd_history VALUES (1);
CREATE TABLE odd_history_partitioned (LIKE odd_history_history) PARTITION BY RANGE (system_time_end);
UPDATE periods.system_versioning SET history_table_name = 'odd_history_partitioned' WHERE table_name = 'odd_history'::regclass;
UPDATE odd_history SET id = 2;
TRUNCATE odd_history;
UPDATE periods.system_versioning SET history_table_name = 'odd_history_history' WHERE table_name = 'odd_history'::regclass;
SELECT periods.drop_system_versioning('odd_history', drop_behavior => 'CASCADE', purge => true);
DROP TABLE odd_history, odd_history_partitioned;
