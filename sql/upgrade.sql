/*
 * Upgrade from 7.0.0.  This runs after the extension was uninstalled, and
 * installs its own.
 */

/* Leave out CONTEXT, which has line numbers of our functions */
\set SHOW_CONTEXT never

/* The properties of the extension's objects that an upgrade could get wrong */
CREATE VIEW extension_contents AS
    WITH member (classid, objid) AS (
        SELECT d.classid, d.objid
        FROM pg_depend AS d
        JOIN pg_extension AS e ON (d.refclassid, d.refobjid) = ('pg_extension'::regclass, e.oid)
        WHERE d.deptype = 'e' AND e.extname = 'periods'
    )
    SELECT pg_describe_object(m.classid, m.objid, 0) AS object, 'exists' AS property, '' AS value
    FROM member AS m
    UNION ALL
    SELECT m.objid::regprocedure::text, 'definition', pg_get_functiondef(m.objid)
    FROM member AS m
    WHERE m.classid = 'pg_proc'::regclass
    UNION ALL
    SELECT m.objid::regprocedure::text, 'privileges', p.proacl::text
    FROM member AS m
    JOIN pg_proc AS p ON (m.classid, m.objid) = ('pg_proc'::regclass, p.oid)
    UNION ALL
    SELECT c.oid::regclass::text, 'privileges', c.relacl::text
    FROM member AS m
    JOIN pg_class AS c ON (m.classid, m.objid) = ('pg_class'::regclass, c.oid)
    UNION ALL
    SELECT c.oid::regclass::text, 'comment', obj_description(c.oid, 'pg_class')
    FROM member AS m
    JOIN pg_class AS c ON (m.classid, m.objid) = ('pg_class'::regclass, c.oid)
    UNION ALL
    SELECT c.oid::regclass::text, 'definition', pg_get_viewdef(c.oid)
    FROM member AS m
    JOIN pg_class AS c ON (m.classid, m.objid) = ('pg_class'::regclass, c.oid)
    WHERE c.relkind = 'v'
    UNION ALL
    SELECT n.nspname, 'privileges', n.nspacl::text
    FROM member AS m
    JOIN pg_namespace AS n ON (m.classid, m.objid) = ('pg_namespace'::regclass, n.oid)
    UNION ALL
    SELECT e.enumtypid::regtype::text, 'label', concat_ws(' ', e.enumsortorder, e.enumlabel)
    FROM member AS m
    JOIN pg_enum AS e ON (m.classid, m.objid) = ('pg_type'::regclass, e.enumtypid)
    UNION ALL
    SELECT format('%s.%s', a.attrelid::regclass, a.attname), 'column',
           concat_ws(' ', a.attnum, format_type(a.atttypid, a.atttypmod), a.attnotnull, pg_get_expr(ad.adbin, ad.adrelid))
    FROM member AS m
    JOIN pg_attribute AS a ON (m.classid, m.objid) = ('pg_class'::regclass, a.attrelid)
    LEFT JOIN pg_attrdef AS ad ON (ad.adrelid, ad.adnum) = (a.attrelid, a.attnum)
    WHERE a.attnum > 0
    UNION ALL
    SELECT format('%s.%s', c.conrelid::regclass, c.conname), 'constraint', pg_get_constraintdef(c.oid)
    FROM member AS m
    JOIN pg_constraint AS c ON (m.classid, m.objid) = ('pg_class'::regclass, c.conrelid)
    UNION ALL
    SELECT e.evtname, 'event trigger', concat_ws(' ', e.evtevent, e.evtfoid::regprocedure, e.evtenabled)
    FROM member AS m
    JOIN pg_event_trigger AS e ON (m.classid, m.objid) = ('pg_event_trigger'::regclass, e.oid)
    UNION ALL
    SELECT 'extension', 'version', e.extversion
    FROM pg_extension AS e
    WHERE e.extname = 'periods'
    UNION ALL
    SELECT 'extension', 'dumped table', u.relid::regclass::text
    FROM pg_extension AS e
    CROSS JOIN LATERAL unnest(e.extconfig) AS u (relid)
    WHERE e.extname = 'periods';

CREATE EXTENSION periods VERSION '7.0.0';

/* PostgreSQL 11 and older named a foreign key after its first column only, and pg_upgrade keeps that name */
ALTER TABLE periods.system_versioning
    RENAME CONSTRAINT system_versioning_table_name_period_name_fkey TO system_versioning_table_name_fkey;

/* A table with history from before the upgrade */
CREATE TABLE upg (id integer PRIMARY KEY, val text);
SELECT periods.add_system_time_period('upg');
SELECT periods.add_system_versioning('upg');
INSERT INTO upg (id, val) VALUES (1, 'before');
UPDATE upg SET val = 'before, updated';

/* 7.0.0 allowed this, although the history lacks the column, and all changes after that */
CREATE TABLE upg_incomplete (id integer PRIMARY KEY);
SELECT periods.add_system_time_period('upg_incomplete');
SELECT periods.add_system_versioning('upg_incomplete');
ALTER TABLE upg_incomplete ADD COLUMN extra text;
ALTER TABLE upg_incomplete DISABLE TRIGGER upg_incomplete_system_time_write_history;

/* 7.0.0 didn't carry the second GRANT and the row-level security over to the history */
GRANT SELECT ON upg TO PUBLIC;
GRANT SELECT ON upg TO pg_monitor;
ALTER TABLE upg ENABLE ROW LEVEL SECURITY;
SELECT relrowsecurity, relacl::text ~ 'pg_monitor=r' AS has_grant FROM pg_class WHERE oid = 'upg_history'::regclass;

/* The upgrade must refuse to drop anything that is in use */
CREATE EXTENSION btree_gist;
CREATE TABLE app (id integer, s integer, e integer);
SELECT periods.add_period('app', 'p', 's', 'e');
ALTER EXTENSION periods UPDATE; -- fails
SELECT periods.add_unique_key('app', ARRAY['id'], 'p', key_name => 'app_uk');
SELECT periods.add_foreign_key('app', ARRAY['id'], 'p', 'app_uk', key_name => 'app_fk');
ALTER TABLE app ADD PRIMARY KEY (id, s, e);
SELECT periods.add_for_portion_view('app', 'p');
ALTER EXTENSION periods UPDATE; -- fails
SELECT periods.drop_period('app', 'p', 'CASCADE');
CREATE VIEW app_view AS SELECT periods.contains(s, e, 5) FROM app;
ALTER EXTENSION periods UPDATE; -- fails
DROP VIEW app_view;
DROP TABLE app;
SELECT extversion FROM pg_extension WHERE extname = 'periods';

ALTER EXTENSION periods UPDATE;
SELECT extversion FROM pg_extension WHERE extname = 'periods';

/* The upgrade does, and not in a way that makes pg_dump leave out the privileges */
SELECT relrowsecurity, relacl::text ~ 'pg_monitor=r' AS has_grant FROM pg_class WHERE oid = 'upg_history'::regclass;
SELECT count(*) FROM pg_init_privs WHERE (classoid, objoid) = ('pg_class'::regclass, 'upg_history'::regclass);

/* What the upgrade warned about can be corrected */
BEGIN;
SELECT periods.drop_system_versioning('upg_incomplete');
ALTER TABLE upg_incomplete_history ADD COLUMN extra text;
ALTER TABLE upg_incomplete ENABLE TRIGGER upg_incomplete_system_time_write_history;
SELECT periods.add_system_versioning('upg_incomplete');
COMMIT;
SELECT periods.drop_system_versioning('upg_incomplete', drop_behavior => 'CASCADE', purge => true);
DROP TABLE upg_incomplete;

/* Versioning goes on as before */
UPDATE upg SET val = 'after';
SELECT id, val FROM upg_with_history ORDER BY system_time_start;
ALTER TABLE upg DROP CONSTRAINT upg_system_time_check; -- fails
SELECT periods.drop_system_versioning('upg');
ALTER TABLE upg ADD COLUMN note text;
ALTER TABLE upg_history ADD COLUMN note text;
SELECT periods.add_system_versioning('upg');
UPDATE upg SET note = 'altered';
SELECT id, val, note FROM upg_with_history ORDER BY system_time_start;
SELECT periods.drop_system_versioning('upg', drop_behavior => 'CASCADE', purge => true);
DROP TABLE upg;

/* An upgraded extension is the same as a new one */
CREATE TEMP TABLE upgraded AS TABLE extension_contents;
DROP EXTENSION periods;
CREATE EXTENSION periods;
SELECT count(*) > 100 AS has_contents FROM extension_contents;
SELECT * FROM upgraded EXCEPT ALL TABLE extension_contents;
SELECT * FROM extension_contents EXCEPT ALL TABLE upgraded;

DROP EXTENSION periods;
DROP EXTENSION btree_gist;
DROP VIEW extension_contents;
