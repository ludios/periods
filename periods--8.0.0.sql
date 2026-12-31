-- complain if script is sourced in psql, rather than via CREATE EXTENSION
\echo Use "CREATE EXTENSION periods" to load this file. \quit

/* This extension is non-relocatable */
CREATE SCHEMA periods;
GRANT USAGE ON SCHEMA periods TO PUBLIC;

CREATE TYPE periods.drop_behavior AS ENUM ('CASCADE', 'RESTRICT');

/*
 * All referencing columns must be either name or regsomething in order for
 * pg_dump to work properly.  Plain OIDs are not allowed but attribute numbers
 * are, so that we don't have to track renames.
 *
 * Anything declared as regsomething and created for the period (such as the
 * "__as_of" function), should be UNIQUE.  If Postgres already verifies
 * uniqueness, such as constraint names on a table, then we don't need to do it
 * also.
 *
 * The other tables refer to periods.periods, but without a foreign key, because
 * pg_restore --jobs can load the rows of these tables in any order.
 */

CREATE TABLE periods.periods (
    table_name regclass NOT NULL,
    period_name name NOT NULL,
    start_column_name name NOT NULL,
    end_column_name name NOT NULL,
    range_type regtype NOT NULL,
    bounds_check_constraint name NOT NULL,

    PRIMARY KEY (table_name, period_name),

    CHECK (start_column_name <> end_column_name),
    CONSTRAINT periods_period_name_check CHECK (period_name = 'system_time')
);
GRANT SELECT ON TABLE periods.periods TO PUBLIC;
SELECT pg_catalog.pg_extension_config_dump('periods.periods', '');

COMMENT ON TABLE periods.periods IS 'The main catalog for periods.  All "DDL" operations for periods must first call _serialize().';

CREATE TABLE periods.system_time_periods (
    table_name regclass NOT NULL,
    period_name name NOT NULL,
    infinity_check_constraint name NOT NULL,
    generated_always_trigger name NOT NULL,
    write_history_trigger name NOT NULL,
    truncate_trigger name NOT NULL,
    excluded_column_names name[] NOT NULL DEFAULT '{}',

    PRIMARY KEY (table_name, period_name),

    CHECK (period_name = 'system_time')
);
GRANT SELECT ON TABLE periods.system_time_periods TO PUBLIC;
SELECT pg_catalog.pg_extension_config_dump('periods.system_time_periods', '');

CREATE VIEW periods.information_schema__periods AS
    SELECT current_catalog AS table_catalog,
           n.nspname AS table_schema,
           c.relname AS table_name,
           p.period_name,
           p.start_column_name,
           p.end_column_name
    FROM periods.periods AS p
    JOIN pg_catalog.pg_class AS c ON c.oid = p.table_name
    JOIN pg_catalog.pg_namespace AS n ON n.oid = c.relnamespace;

CREATE TABLE periods.system_versioning (
    table_name regclass NOT NULL,
    period_name name NOT NULL,
    history_table_name regclass NOT NULL,
    view_name regclass NOT NULL,

    -- These functions should be of type regprocedure, but that blocks pg_upgrade.
    func_as_of text NOT NULL,
    func_between text NOT NULL,
    func_between_symmetric text NOT NULL,
    func_from_to text NOT NULL,

    PRIMARY KEY (table_name),

    CHECK (period_name = 'system_time'),

    UNIQUE (history_table_name),
    UNIQUE (view_name),
    UNIQUE (func_as_of),
    UNIQUE (func_between),
    UNIQUE (func_between_symmetric),
    UNIQUE (func_from_to)
);
GRANT SELECT ON TABLE periods.system_versioning TO PUBLIC;
SELECT pg_catalog.pg_extension_config_dump('periods.system_versioning', '');

COMMENT ON TABLE periods.system_versioning IS 'A registry of tables with SYSTEM VERSIONING';

/*
 * A row for each table that _serialize() was ever called for.  Rows can outlive
 * their table, and don't mean anything.  This has plain OIDs because pg_dump
 * leaves the rows out.
 */
CREATE TABLE periods._ddl_locks (
    table_id oid NOT NULL,

    PRIMARY KEY (table_id)
);

/*
 * Functions.
 *
 * Those that change our catalogs come in pairs.  Everybody may call, for
 * example, add_system_versioning().  It runs with the privileges of its caller,
 * and does nothing but call _add_system_versioning(), with the caller's role as
 * an additional first argument.  That one is SECURITY DEFINER, because only the
 * extension's owner, usually a superuser, may write to our catalogs.  It has to
 * check whether the caller may do this.
 *
 * Functions whose name starts with "_" are for the extension's own use.  Only
 * the extension's owner may call them.
 *
 * Each SECURITY DEFINER function must set a search_path of pg_catalog, pg_temp.
 * Otherwise, a caller could make it use a function from another schema, or a
 * temporary view, in place of PostgreSQL's own.
 */

/*
 * Raise an error unless a role may act as the owner of a table.  This is the
 * test that PostgreSQL applies to ALTER TABLE: membership in the owning role
 * counts, but only if the role has its privileges without a SET ROLE.  This also
 * keeps the owner from changing until the end of the transaction.
 *
 * caller:     the role.  May be NULL only if the table was dropped.
 * table_name: the table.  If it was dropped already, there is nothing left to
 *             protect, and this returns normally.
 */
CREATE FUNCTION periods._require_table_owner(caller oid, table_name regclass)
 RETURNS void
 LANGUAGE c
AS 'MODULE_PATHNAME', 'require_table_owner';

/*
 * Begin a periods DDL operation: wait for other periods DDL on the same table,
 * keep out any more of it until the end of the transaction, and check that the
 * caller owns the table.  Every function that changes our catalogs must call
 * this first.
 *
 * A REPEATABLE READ transaction doesn't see an operation that ended after its
 * snapshot was taken, and could contradict it.  PostgreSQL raises a
 * serialization error here for such a transaction, because it doesn't see the
 * row that is in its way.
 *
 * caller:     the role that asks for the operation.  May be NULL only if the
 *             table was dropped.
 * table_name: the table that the operation is about.
 */
CREATE FUNCTION periods._serialize(caller oid, table_name regclass)
 RETURNS void
 LANGUAGE sql
 SET search_path TO pg_catalog, pg_temp
AS
$function$
/* Do this before anything locks the table, or else two operations could deadlock */
INSERT INTO periods._ddl_locks (table_id)
VALUES (table_name)
ON CONFLICT (table_id) DO UPDATE SET table_id = EXCLUDED.table_id;

SELECT periods._require_table_owner(caller, table_name);
$function$;

/*
 * Return a name for an object that belongs to a table, short enough for
 * PostgreSQL not to truncate it.
 *
 * resizable: the parts which may be shortened, such as the table's name.
 * fixed:     a last part which is kept whole, or NULL.
 * separator: goes between the parts.
 * extra:     how many bytes to leave free, for the caller to add something.
 */
CREATE FUNCTION periods._choose_name(resizable text[], fixed text DEFAULT NULL, separator text DEFAULT '_', extra integer DEFAULT 2)
 RETURNS name
 IMMUTABLE
 LANGUAGE plpgsql
AS
$function$
#variable_conflict use_variable
DECLARE
    max_length integer;
    result text;

    NAMEDATALEN CONSTANT integer := 64;
BEGIN
    /*
     * Reduce the resizable texts until they and the fixed text fit in
     * NAMEDATALEN.  This probably isn't very efficient but it's not on a hot
     * code path so we don't care.
     */

    SELECT max(length(t))
    INTO max_length
    FROM unnest(resizable) AS u (t);

    LOOP
        result := format('%s%s', array_to_string(resizable, separator), separator || fixed);
        IF octet_length(result) <= NAMEDATALEN-extra-1 THEN
            RETURN result;
        END IF;

        max_length := max_length - 1;
        resizable := ARRAY (
            SELECT left(t, max_length)
            FROM unnest(resizable) WITH ORDINALITY AS u (t, o)
            ORDER BY o
        );
    END LOOP;
END;
$function$;

/*
 * Run a command as the owner of a table.  Use this for each command that can
 * call functions which that role chose.  ALTER TABLE ... SET NOT NULL does so:
 * it looks at the CHECK constraints of the table, and calls a function in them
 * if its arguments are constant.
 *
 * Changes that such a function makes to settings, such as search_path, end with
 * the command.
 */
CREATE FUNCTION periods._execute_as_owner(table_name regclass, command text)
 RETURNS void
 LANGUAGE c
 STRICT
AS 'MODULE_PATHNAME', 'execute_as_owner';

/*
 * Return the names of the columns that only one of two different tables has, or
 * whose type, type modifier or collation isn't the same in both.  The names are
 * quoted if necessary, and separated by commas.  Returns NULL if there are none.
 */
CREATE FUNCTION periods._different_columns(regclass, regclass)
 RETURNS text
 LANGUAGE sql
 STABLE
 SET search_path TO pg_catalog, pg_temp
AS
$function$
SELECT string_agg(DISTINCT quote_ident(c.attname), ', ')
FROM (
    SELECT a.attname
    FROM pg_catalog.pg_attribute AS a
    WHERE a.attrelid IN ($1, $2)
      AND a.attnum > 0
      AND NOT a.attisdropped
    GROUP BY a.attname, a.atttypid, a.atttypmod, a.attcollation
    HAVING count(*) = 1
) AS c;
$function$;

/*
 * Find tables with SYSTEM VERSIONING whose columns aren't those of their history
 * table, or that lack an enabled trigger which the extension needs.  Their
 * history would become incomplete, or writing it would fail.
 *
 * table_names: the tables to look at.  Those without SYSTEM VERSIONING have no
 *              such problem.
 *
 * Returns an error message for each problem.
 */
CREATE FUNCTION periods._versioning_problems(table_names regclass[])
 RETURNS SETOF text
 LANGUAGE sql
 STABLE
 SET search_path TO pg_catalog, pg_temp
AS
$function$
SELECT format('table "%s" and its history table "%s" must have the same columns, but these differ: %s',
              sv.table_name, sv.history_table_name, d.columns)
FROM periods.system_versioning AS sv
CROSS JOIN LATERAL periods._different_columns(sv.table_name, sv.history_table_name) AS d (columns)
WHERE sv.table_name = ANY (table_names)
  AND d.columns IS NOT NULL

UNION ALL

/*
 * CREATE OR REPLACE TRIGGER can have changed what a trigger does, so compare its
 * definition instead of looking for its name.  A trigger is enabled in normal
 * sessions if tgenabled is "O" (the default) or "A" (always).
 */
SELECT format('table "%s" must have this trigger enabled because it has SYSTEM VERSIONING: %s',
              sv.table_name, d.definition)
FROM periods.system_versioning AS sv
CROSS JOIN (VALUES
    ('BEFORE INSERT OR UPDATE ON %s FOR EACH ROW EXECUTE FUNCTION periods.generated_always_as_row_start_end()'),
    ('AFTER INSERT OR DELETE OR UPDATE ON %s FOR EACH ROW EXECUTE FUNCTION periods.write_history()'),
    ('AFTER TRUNCATE ON %s FOR EACH STATEMENT EXECUTE FUNCTION periods.truncate_system_versioning()')
) AS needed (template)
CROSS JOIN LATERAL format(needed.template, sv.table_name) AS d (definition)
WHERE sv.table_name = ANY (table_names)
  AND NOT EXISTS (
        SELECT FROM pg_catalog.pg_trigger AS t
        WHERE t.tgrelid = sv.table_name
          AND t.tgenabled IN ('O', 'A')
          AND pg_catalog.pg_get_triggerdef(t.oid) = format('CREATE TRIGGER %I %s', t.tgname, d.definition))
ORDER BY 1;
$function$;

/*
 * Return the OIDs of the objects that a GRANT or REVOKE command is about.
 *
 * command: from pg_event_trigger_ddl_commands(), whose other columns don't tell
 *          this.
 *
 * Returns NULL for any other command.
 */
CREATE FUNCTION periods._grant_targets(command pg_ddl_command)
 RETURNS oid[]
 LANGUAGE c
 STRICT
AS 'MODULE_PATHNAME', 'grant_targets';

/*
 * Return whether this runs in the script of a CREATE EXTENSION or ALTER
 * EXTENSION UPDATE command, of any extension.
 */
CREATE FUNCTION periods._in_extension_script()
 RETURNS boolean
 LANGUAGE c
AS 'MODULE_PATHNAME', 'in_extension_script';

/*
 * Compare the privileges on the history objects with those on their tables.
 *
 * The history objects of a table are the history table, the view and the
 * functions that add_system_versioning() made for it.  Whoever has been granted
 * SELECT on the table must have been granted SELECT on the history table and
 * the view, and EXECUTE on the functions.  Whoever has been granted SELECT on a
 * column of the table must have been granted that on the same column of the
 * history table and the view.  Nobody may have been granted anything else, not
 * even their owner.
 *
 * This looks at the access control lists, and doesn't ask what a role may do.
 * A superuser or a member of another role may do more than was granted to it.
 *
 * Returns a row for each difference:
 *
 * table_name:   the table.
 * object_id,
 * object_type,
 * object_name:  the history object, as TABLE or FUNCTION.
 * privilege:    what the history object has too much or lacks, in the syntax of
 *               GRANT and REVOKE, such as "SELECT (id)" for a column.
 * grantee:      the role, quoted for use in SQL.
 * is_granted:   whether the history object has it, but shouldn't (true), or
 *               the other way round (false).
 */
CREATE FUNCTION periods._wrong_privileges(
    OUT table_name regclass,
    OUT object_id oid,
    OUT object_type text,
    OUT object_name text,
    OUT privilege text,
    OUT grantee text,
    OUT is_granted boolean)
 RETURNS SETOF record
 LANGUAGE sql
 STABLE
 SET search_path TO pg_catalog, pg_temp
AS
$function$
WITH
objects (table_name, object_id, object_type, privilege, acl) AS (
    SELECT sv.table_name, c.oid, 'TABLE', 'SELECT',
           COALESCE(c.relacl, acldefault('r', c.relowner))
    FROM periods.system_versioning AS sv
    JOIN pg_catalog.pg_class AS c ON c.oid IN (sv.history_table_name, sv.view_name)

    UNION ALL

    SELECT sv.table_name, p.oid, 'FUNCTION', 'EXECUTE',
           COALESCE(p.proacl, acldefault('f', p.proowner))
    FROM periods.system_versioning AS sv
    JOIN pg_catalog.pg_proc AS p ON p.oid = ANY (ARRAY[sv.func_as_of, sv.func_between, sv.func_between_symmetric, sv.func_from_to]::regprocedure[])
),
wanted (object_id, privilege, grantee) AS (
    SELECT o.object_id, o.privilege, acl.grantee
    FROM objects AS o
    JOIN pg_catalog.pg_class AS c ON c.oid = o.table_name
    CROSS JOIN LATERAL aclexplode(COALESCE(c.relacl, acldefault('r', c.relowner))) AS acl
    WHERE acl.privilege_type = 'SELECT'

    UNION ALL

    SELECT a.attrelid, format('SELECT (%I)', a.attname), acl.grantee
    FROM objects AS o
    JOIN pg_catalog.pg_attribute AS ta ON ta.attrelid = o.table_name
    JOIN pg_catalog.pg_attribute AS a ON (a.attrelid, a.attname) = (o.object_id, ta.attname)
    CROSS JOIN LATERAL aclexplode(ta.attacl) AS acl
    WHERE o.object_type = 'TABLE'
      AND NOT a.attisdropped
      AND acl.privilege_type = 'SELECT'
),
actual (object_id, privilege, grantee) AS (
    SELECT o.object_id, u.privilege, acl.grantee
    FROM objects AS o
    CROSS JOIN LATERAL (
        SELECT e.privilege_type, e.grantee, e.is_grantable
        FROM aclexplode(o.acl) AS e
        UNION ALL
        SELECT format('%s (%I)', e.privilege_type, a.attname), e.grantee, e.is_grantable
        FROM pg_catalog.pg_attribute AS a
        CROSS JOIN LATERAL aclexplode(a.attacl) AS e
        WHERE (o.object_type, o.object_id) = ('TABLE', a.attrelid)
          AND NOT a.attisdropped
        ) AS acl
    CROSS JOIN LATERAL (
        VALUES (acl.privilege_type, true),
               ('GRANT OPTION FOR ' || acl.privilege_type, acl.is_grantable)
        ) AS u (privilege, is_granted)
    WHERE u.is_granted
)
SELECT o.table_name, o.object_id, o.object_type,
       CASE o.object_type WHEN 'TABLE' THEN o.object_id::regclass::text ELSE o.object_id::regprocedure::text END,
       d.privilege,
       CASE d.grantee WHEN 0 THEN 'PUBLIC' ELSE d.grantee::regrole::text END,
       d.is_granted
FROM (
    SELECT a.*, true FROM (TABLE actual EXCEPT TABLE wanted) AS a
    UNION ALL
    SELECT w.*, false FROM (TABLE wanted EXCEPT TABLE actual) AS w
) AS d (object_id, privilege, grantee, is_granted)
JOIN objects AS o USING (object_id);
$function$;

/*
 * Give the history objects of all tables the owners of those tables and the
 * privileges that _wrong_privileges() describes.  Also give the history table
 * row-level security if the table has it, and make the view apply it.
 *
 * This doesn't fire event triggers, because our own would reject these GRANT
 * and REVOKE commands.
 */
CREATE FUNCTION periods._sync_history_objects()
 RETURNS void
 LANGUAGE plpgsql
 SET search_path TO pg_catalog, pg_temp
 SET event_triggers TO off
AS
$function$
#variable_conflict use_variable
DECLARE
    cmd text;
    r record;
BEGIN
    /* A change of the owner changes the privileges too, so do this first */
    FOR cmd IN
        SELECT format('ALTER %s %s OWNER TO %s',
            CASE ht.relkind
                WHEN 'r' THEN 'TABLE'
                WHEN 'v' THEN 'VIEW'
            END,
            ht.oid::regclass, t.relowner::regrole)
        FROM periods.system_versioning AS sv
        JOIN pg_catalog.pg_class AS t ON t.oid = sv.table_name
        JOIN pg_catalog.pg_class AS ht ON ht.oid IN (sv.history_table_name, sv.view_name)
        WHERE t.relowner <> ht.relowner

        UNION ALL

        SELECT format('ALTER FUNCTION %s OWNER TO %s', p.oid::regprocedure, t.relowner::regrole)
        FROM periods.system_versioning AS sv
        JOIN pg_catalog.pg_class AS t ON t.oid = sv.table_name
        JOIN pg_catalog.pg_proc AS p ON p.oid = ANY (ARRAY[sv.func_as_of, sv.func_between, sv.func_between_symmetric, sv.func_from_to]::regprocedure[])
        WHERE t.relowner <> p.proowner
    LOOP
        EXECUTE cmd;
    END LOOP;

    /* CASCADE takes a privilege also from those who got it through a grant option */
    FOR cmd IN
        SELECT format('REVOKE %s ON %s %s FROM %s CASCADE',
                      wp.privilege, wp.object_type, wp.object_name, string_agg(wp.grantee, ', '))
        FROM periods._wrong_privileges() AS wp
        WHERE wp.is_granted
        GROUP BY wp.privilege, wp.object_type, wp.object_name
    LOOP
        EXECUTE cmd;
    END LOOP;

    FOR cmd IN
        SELECT format('GRANT %s ON %s %s TO %s',
                      wp.privilege, wp.object_type, wp.object_name, string_agg(wp.grantee, ', '))
        FROM periods._wrong_privileges() AS wp
        WHERE NOT wp.is_granted
        GROUP BY wp.privilege, wp.object_type, wp.object_name
    LOOP
        EXECUTE cmd;
    END LOOP;

    /*
     * If the table has row-level security, the history table must have it too.
     * It needs its own policies, because those of the table can mention the
     * table by name.  Until it has some, only roles that bypass row-level
     * security see its rows, which includes its owner unless it is forced.  Don't
     * turn it off if the table doesn't have it: that would show rows which a
     * policy of the history table hides.
     */
    FOR r IN
        SELECT sv.table_name, sv.history_table_name, t.relforcerowsecurity AS is_forced
        FROM periods.system_versioning AS sv
        JOIN pg_catalog.pg_class AS t ON t.oid = sv.table_name
        JOIN pg_catalog.pg_class AS ht ON ht.oid = sv.history_table_name
        WHERE t.relrowsecurity
          AND NOT (ht.relrowsecurity AND ht.relforcerowsecurity >= t.relforcerowsecurity)
    LOOP
        EXECUTE format('ALTER TABLE %s ENABLE ROW LEVEL SECURITY', r.history_table_name);
        IF r.is_forced THEN
            EXECUTE format('ALTER TABLE %s FORCE ROW LEVEL SECURITY', r.history_table_name);
        END IF;
        RAISE WARNING 'history table "%" now has row-level security, because table "%" has it',
            r.history_table_name, r.table_name
            USING HINT = 'The policies of the table don''t apply to the history table. Create policies on it for the roles that should see the history.';
    END LOOP;

    /*
     * The view must apply the policies to whoever uses it, instead of to its
     * owner.  By now, the history table has row-level security if the table does.
     * Leave the other views alone, because this also makes a view that is built
     * on them ask for the privileges of its user.
     */
    FOR cmd IN
        SELECT format('ALTER VIEW %s SET (security_invoker = true)', sv.view_name)
        FROM periods.system_versioning AS sv
        JOIN pg_catalog.pg_class AS ht ON ht.oid = sv.history_table_name
        JOIN pg_catalog.pg_class AS v ON v.oid = sv.view_name
        WHERE ht.relrowsecurity
          AND NOT EXISTS (
            SELECT FROM pg_catalog.pg_options_to_table(v.reloptions) AS o
            WHERE o.option_name = 'security_invoker' AND o.option_value::boolean)
    LOOP
        EXECUTE cmd;
    END LOOP;
END;
$function$;

/*
 * BEFORE INSERT OR UPDATE row trigger on a table with a SYSTEM_TIME period:
 * set the start column to the time of the transaction and the end column to
 * infinity.
 */
CREATE FUNCTION periods.generated_always_as_row_start_end()
 RETURNS trigger
 LANGUAGE c
 STRICT
 SECURITY DEFINER
 SET search_path TO pg_catalog, pg_temp
AS 'MODULE_PATHNAME';

/*
 * AFTER INSERT OR UPDATE OR DELETE row trigger on a table with a SYSTEM_TIME
 * period: if the table has SYSTEM VERSIONING, write the old row to the history
 * table.
 */
CREATE FUNCTION periods.write_history()
 RETURNS trigger
 LANGUAGE c
 STRICT
 SECURITY DEFINER
 SET search_path TO pg_catalog, pg_temp
AS 'MODULE_PATHNAME';

/*
 * AFTER TRUNCATE trigger on a table with a SYSTEM_TIME period: if the table
 * has SYSTEM VERSIONING, truncate the history table too.
 */
CREATE FUNCTION periods.truncate_system_versioning()
 RETURNS trigger
 LANGUAGE c
 STRICT
 SECURITY DEFINER
 SET search_path TO pg_catalog, pg_temp
AS 'MODULE_PATHNAME';

/*
 * Add a SYSTEM_TIME period to a table.  Always returns true.
 *
 * table_class:               the table.
 * start_column_name,
 * end_column_name:           the columns of the period.  They are created if
 *                            they don't exist.
 * bounds_check_constraint,
 * infinity_check_constraint: names for the CHECK constraints "start < end" and
 *                            "end = infinity".  A constraint of that name must
 *                            match, if there is one.  If NULL, use any existing
 *                            constraint that matches, or else choose a name.
 * generated_always_trigger,
 * write_history_trigger,
 * truncate_trigger:          names for the triggers.  If NULL, choose one.
 * excluded_column_names:     an UPDATE which changes only these columns
 *                            neither starts a new row version nor writes
 *                            history.
 */
CREATE FUNCTION periods.add_system_time_period(
    table_class regclass,
    start_column_name name DEFAULT 'system_time_start',
    end_column_name name DEFAULT 'system_time_end',
    bounds_check_constraint name DEFAULT NULL,
    infinity_check_constraint name DEFAULT NULL,
    generated_always_trigger name DEFAULT NULL,
    write_history_trigger name DEFAULT NULL,
    truncate_trigger name DEFAULT NULL,
    excluded_column_names name[] DEFAULT '{}')
 RETURNS boolean
 LANGUAGE c
AS 'MODULE_PATHNAME', 'call_internal_function';

CREATE FUNCTION periods._add_system_time_period(
    caller oid,
    table_class regclass,
    start_column_name name,
    end_column_name name,
    bounds_check_constraint name,
    infinity_check_constraint name,
    generated_always_trigger name,
    write_history_trigger name,
    truncate_trigger name,
    excluded_column_names name[])
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO pg_catalog, pg_temp
AS
$function$
#variable_conflict use_variable
DECLARE
    period_name CONSTANT name := 'system_time';

    schema_name name;
    table_name name;
    kind "char";
    persistence "char";
    alter_commands text[] DEFAULT '{}';

    start_attnum smallint;
    start_type oid;
    start_notnull boolean;

    end_attnum smallint;
    end_type oid;
    end_notnull boolean;

    excluded_column_name name;

    DATE_OID CONSTANT integer := 1082;
    TIMESTAMP_OID CONSTANT integer := 1114;
    TIMESTAMPTZ_OID CONSTANT integer := 1184;
    range_type regtype;
BEGIN
    IF table_class IS NULL THEN
        RAISE EXCEPTION 'no table name specified';
    END IF;

    /* Always serialize operations on our catalogs */
    PERFORM periods._serialize(caller, table_class);

    /*
     * REFERENCES:
     *     SQL:2016 4.15.2.2
     *     SQL:2016 11.7
     *     SQL:2016 11.27
     */

    /* Don't allow anything on system versioning history tables (this will be relaxed later) */
    IF EXISTS (SELECT FROM periods.system_versioning AS sv WHERE sv.history_table_name = table_class) THEN
        RAISE EXCEPTION 'history tables for SYSTEM VERSIONING cannot have periods';
    END IF;

    /* Must be a regular persistent base table. SQL:2016 11.27 SR 2 */

    SELECT n.nspname, c.relname, c.relpersistence, c.relkind
    INTO schema_name, table_name, persistence, kind
    FROM pg_catalog.pg_class AS c
    JOIN pg_catalog.pg_namespace AS n ON n.oid = c.relnamespace
    WHERE c.oid = table_class;

    IF kind <> 'r' THEN
        /*
         * The main reason partitioned tables aren't supported yet is simply
         * beceuase I haven't put any thought into it.
         * Maybe it's trivial, maybe not.
         */
        IF kind = 'p' THEN
            RAISE EXCEPTION 'partitioned tables are not supported yet';
        END IF;

        RAISE EXCEPTION 'relation % is not a table', table_class;
    END IF;

    IF persistence <> 'p' THEN
        /* We could probably accept unlogged tables but what's the point? */
        RAISE EXCEPTION 'table "%" must be persistent', table_class;
    END IF;

    /*
     * Check if period already exists.
     *
     * SQL:2016 11.27 SR 4.a
     */
    IF EXISTS (SELECT FROM periods.periods AS p WHERE (p.table_name, p.period_name) = (table_class, period_name)) THEN
        RAISE EXCEPTION 'period for SYSTEM_TIME already exists on table "%"', table_class;
    END IF;

    /*
     * Although we are not creating a new object, the SQL standard says that
     * periods are in the same namespace as columns, so prevent that.
     *
     * SQL:2016 11.27 SR 4.b
     */
    IF EXISTS (SELECT FROM pg_catalog.pg_attribute AS a WHERE (a.attrelid, a.attname) = (table_class, period_name)) THEN
        RAISE EXCEPTION 'a column named system_time already exists for table "%"', table_class;
    END IF;

    /* The standard says that the columns must not exist already, but we don't obey that rule for now. */

    /* Get start column information */
    SELECT a.attnum, a.atttypid,
           a.attnotnull AND NOT EXISTS (
               SELECT FROM pg_catalog.pg_constraint AS c
               WHERE (c.conrelid, c.contype) = (a.attrelid, 'n')
                 AND c.conkey = ARRAY[a.attnum]
                 AND NOT c.convalidated)
    INTO start_attnum, start_type, start_notnull
    FROM pg_catalog.pg_attribute AS a
    WHERE (a.attrelid, a.attname) = (table_class, start_column_name);

    IF NOT FOUND THEN
       /*
        * First add the column with DEFAULT of -infinity to fill the
        * current rows, then replace the DEFAULT with transaction_timestamp() for future
        * rows.
        *
        * The default value is just for self-documentation anyway because
        * the trigger will enforce the value.
        */
        alter_commands := alter_commands || format('ADD COLUMN %I timestamp with time zone NOT NULL DEFAULT ''-infinity''', start_column_name);

        start_attnum := 0;
        start_type := 'timestamp with time zone'::regtype;
        start_notnull := true;
    END IF;
    alter_commands := alter_commands || format('ALTER COLUMN %I SET DEFAULT transaction_timestamp()', start_column_name);

    IF start_attnum < 0 THEN
        RAISE EXCEPTION 'system columns cannot be used in periods';
    END IF;

    /* Get end column information */
    SELECT a.attnum, a.atttypid,
           a.attnotnull AND NOT EXISTS (
               SELECT FROM pg_catalog.pg_constraint AS c
               WHERE (c.conrelid, c.contype) = (a.attrelid, 'n')
                 AND c.conkey = ARRAY[a.attnum]
                 AND NOT c.convalidated)
    INTO end_attnum, end_type, end_notnull
    FROM pg_catalog.pg_attribute AS a
    WHERE (a.attrelid, a.attname) = (table_class, end_column_name);

    IF NOT FOUND THEN
        alter_commands := alter_commands || format('ADD COLUMN %I timestamp with time zone NOT NULL DEFAULT ''infinity''', end_column_name);

        end_attnum := 0;
        end_type := 'timestamp with time zone'::regtype;
        end_notnull := true;
    ELSE
        alter_commands := alter_commands || format('ALTER COLUMN %I SET DEFAULT ''infinity''', end_column_name);
    END IF;

    IF end_attnum < 0 THEN
        RAISE EXCEPTION 'system columns cannot be used in periods';
    END IF;

    /* Verify compatibility of start/end columns */
    IF start_type::regtype NOT IN ('date', 'timestamp without time zone', 'timestamp with time zone') THEN
        RAISE EXCEPTION 'SYSTEM_TIME periods must be of type "date", "timestamp without time zone", or "timestamp with time zone"';
    END IF;
    IF start_type <> end_type THEN
        RAISE EXCEPTION 'start and end columns must be of same type';
    END IF;

    /* Get appropriate range type */
    CASE start_type
        WHEN DATE_OID THEN range_type := 'daterange';
        WHEN TIMESTAMP_OID THEN range_type := 'tsrange';
        WHEN TIMESTAMPTZ_OID THEN range_type := 'tstzrange';
    ELSE
        RAISE EXCEPTION 'unexpected data type: "%"', start_type::regtype;
    END CASE;

    /*
     * Period columns must not be nullable.  This also validates a NOT NULL
     * constraint that is NOT VALID.
     */
    IF NOT start_notnull THEN
        alter_commands := alter_commands || format('ALTER COLUMN %I SET NOT NULL', start_column_name);
    END IF;
    IF NOT end_notnull THEN
        alter_commands := alter_commands || format('ALTER COLUMN %I SET NOT NULL', end_column_name);
    END IF;

    /*
     * Find and appropriate a CHECK constraint to make sure that start < end.
     * Create one if necessary.
     *
     * SQL:2016 11.27 GR 2.b
     */
    DECLARE
        condef CONSTANT text := format('CHECK ((%I < %I))', start_column_name, end_column_name);
        context text;
    BEGIN
        IF bounds_check_constraint IS NOT NULL THEN
            /* We were given a name, does it exist? */
            SELECT pg_catalog.pg_get_constraintdef(c.oid)
            INTO context
            FROM pg_catalog.pg_constraint AS c
            WHERE (c.conrelid, c.conname) = (table_class, bounds_check_constraint)
              AND c.contype = 'c';

            IF FOUND THEN
                /* Does it match? */
                IF context <> condef THEN
                    RAISE EXCEPTION 'constraint "%" on table "%" does not match', bounds_check_constraint, table_class;
                END IF;
            ELSE
                /* If it doesn't exist, we'll use the name for the one we create. */
                alter_commands := alter_commands || format('ADD CONSTRAINT %I %s', bounds_check_constraint, condef);
            END IF;
        ELSE
            /* No name given, can we appropriate one? */
            SELECT c.conname
            INTO bounds_check_constraint
            FROM pg_catalog.pg_constraint AS c
            WHERE c.conrelid = table_class
              AND c.contype = 'c'
              AND pg_catalog.pg_get_constraintdef(c.oid) = condef;

            /* Make our own then */
            IF NOT FOUND THEN
                bounds_check_constraint := periods._choose_name(ARRAY[table_name, period_name], 'check');
                alter_commands := alter_commands || format('ADD CONSTRAINT %I %s', bounds_check_constraint, condef);
            END IF;
        END IF;
    END;

    /*
     * Find and appropriate a CHECK constraint to make sure that end = 'infinity'.
     * Create one if necessary.
     *
     * SQL:2016 4.15.2.2
     */
    DECLARE
        condef CONSTANT text := format('CHECK ((%I = ''infinity''::timestamp with time zone))', end_column_name);
        context text;
    BEGIN
        IF infinity_check_constraint IS NOT NULL THEN
            /* We were given a name, does it exist? */
            SELECT pg_catalog.pg_get_constraintdef(c.oid)
            INTO context
            FROM pg_catalog.pg_constraint AS c
            WHERE (c.conrelid, c.conname) = (table_class, infinity_check_constraint)
              AND c.contype = 'c';

            IF FOUND THEN
                /* Does it match? */
                IF context <> condef THEN
                    RAISE EXCEPTION 'constraint "%" on table "%" does not match', infinity_check_constraint, table_class;
                END IF;
            ELSE
                /* If it doesn't exist, we'll use the name for the one we create. */
                alter_commands := alter_commands || format('ADD CONSTRAINT %I %s', infinity_check_constraint, condef);
            END IF;
        ELSE
            /* No name given, can we appropriate one? */
            SELECT c.conname
            INTO infinity_check_constraint
            FROM pg_catalog.pg_constraint AS c
            WHERE c.conrelid = table_class
              AND c.contype = 'c'
              AND pg_catalog.pg_get_constraintdef(c.oid) = condef;

            /* Make our own then */
            IF NOT FOUND THEN
                infinity_check_constraint := periods._choose_name(ARRAY[table_name, end_column_name], 'infinity_check');
                alter_commands := alter_commands || format('ADD CONSTRAINT %I %s', infinity_check_constraint, condef);
            END IF;
        END IF;
    END;

    /* If we've created any work for ourselves, do it now */
    IF alter_commands <> '{}' THEN
        PERFORM periods._execute_as_owner(table_class,
            format('ALTER TABLE %I.%I %s', schema_name, table_name, array_to_string(alter_commands, ', ')));
    END IF;

    /* Make sure all the excluded columns exist */
    FOR excluded_column_name IN
        SELECT u.name
        FROM unnest(excluded_column_names) AS u (name)
        WHERE NOT EXISTS (
            SELECT FROM pg_catalog.pg_attribute AS a
            WHERE (a.attrelid, a.attname) = (table_class, u.name))
    LOOP
        RAISE EXCEPTION 'column "%" does not exist', excluded_column_name;
    END LOOP;

    /* Don't allow system columns to be excluded either */
    FOR excluded_column_name IN
        SELECT u.name
        FROM unnest(excluded_column_names) AS u (name)
        JOIN pg_catalog.pg_attribute AS a ON (a.attrelid, a.attname) = (table_class, u.name)
        WHERE a.attnum < 0
    LOOP
        RAISE EXCEPTION 'cannot exclude system column "%"', excluded_column_name;
    END LOOP;

    /* The period's own columns are what this machinery maintains; excluding
     * them would let updates forge the bounds with no history written. */
    FOR excluded_column_name IN
        SELECT u.name
        FROM unnest(excluded_column_names) AS u (name)
        WHERE u.name IN (start_column_name, end_column_name)
    LOOP
        RAISE EXCEPTION 'cannot exclude period column "%"', excluded_column_name;
    END LOOP;

    generated_always_trigger := coalesce(
        generated_always_trigger,
        periods._choose_name(ARRAY[table_name], 'system_time_generated_always'));
    EXECUTE format('CREATE TRIGGER %I BEFORE INSERT OR UPDATE ON %s FOR EACH ROW EXECUTE PROCEDURE periods.generated_always_as_row_start_end()', generated_always_trigger, table_class);

    write_history_trigger := coalesce(
        write_history_trigger,
        periods._choose_name(ARRAY[table_name], 'system_time_write_history'));
    EXECUTE format('CREATE TRIGGER %I AFTER INSERT OR UPDATE OR DELETE ON %s FOR EACH ROW EXECUTE PROCEDURE periods.write_history()', write_history_trigger, table_class);

    truncate_trigger := coalesce(
        truncate_trigger,
        periods._choose_name(ARRAY[table_name], 'truncate'));
    EXECUTE format('CREATE TRIGGER %I AFTER TRUNCATE ON %s FOR EACH STATEMENT EXECUTE PROCEDURE periods.truncate_system_versioning()', truncate_trigger, table_class);

    INSERT INTO periods.periods (table_name, period_name, start_column_name, end_column_name, range_type, bounds_check_constraint)
    VALUES (table_class, period_name, start_column_name, end_column_name, range_type, bounds_check_constraint);

    INSERT INTO periods.system_time_periods (
        table_name, period_name, infinity_check_constraint,
        generated_always_trigger, write_history_trigger, truncate_trigger,
        excluded_column_names)
    VALUES (
        table_class, period_name, infinity_check_constraint,
        generated_always_trigger, write_history_trigger, truncate_trigger,
        excluded_column_names);

    RETURN true;
END;
$function$;

/*
 * Change which columns are excluded from a table's SYSTEM_TIME period.  If the
 * table doesn't have one, this only checks the arguments.
 *
 * table_name:            the table.
 * excluded_column_names: see add_system_time_period().
 */
CREATE FUNCTION periods.set_system_time_period_excluded_columns(
    table_name regclass,
    excluded_column_names name[])
 RETURNS void
 LANGUAGE c
AS 'MODULE_PATHNAME', 'call_internal_function';

CREATE FUNCTION periods._set_system_time_period_excluded_columns(
    caller oid,
    table_name regclass,
    excluded_column_names name[])
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO pg_catalog, pg_temp
AS
$function$
#variable_conflict use_variable
DECLARE
    excluded_column_name name;
    start_column_name name;
    end_column_name name;
BEGIN
    IF table_name IS NULL THEN
        RAISE EXCEPTION 'no table name specified';
    END IF;

    /* Always serialize operations on our catalogs */
    PERFORM periods._serialize(caller, table_name);

    /* Make sure all the excluded columns exist */
    FOR excluded_column_name IN
        SELECT u.name
        FROM unnest(excluded_column_names) AS u (name)
        WHERE NOT EXISTS (
            SELECT FROM pg_catalog.pg_attribute AS a
            WHERE (a.attrelid, a.attname) = (table_name, u.name))
    LOOP
        RAISE EXCEPTION 'column "%" does not exist', excluded_column_name;
    END LOOP;

    /* Don't allow system columns to be excluded either */
    FOR excluded_column_name IN
        SELECT u.name
        FROM unnest(excluded_column_names) AS u (name)
        JOIN pg_catalog.pg_attribute AS a ON (a.attrelid, a.attname) = (table_name, u.name)
        WHERE a.attnum < 0
    LOOP
        RAISE EXCEPTION 'cannot exclude system column "%"', excluded_column_name;
    END LOOP;

    /* The period's own columns are what this machinery maintains; excluding
     * them would let updates forge the bounds with no history written.  When
     * the table has no SYSTEM_TIME period at all, fall through and keep the
     * historical silent no-op of the UPDATE below. */
    SELECT p.start_column_name, p.end_column_name
    INTO start_column_name, end_column_name
    FROM periods.periods AS p
    WHERE (p.table_name, p.period_name) = (table_name, 'system_time');

    IF FOUND THEN
        FOR excluded_column_name IN
            SELECT u.name
            FROM unnest(excluded_column_names) AS u (name)
            WHERE u.name IN (start_column_name, end_column_name)
        LOOP
            RAISE EXCEPTION 'cannot exclude period column "%"', excluded_column_name;
        END LOOP;
    END IF;

    /* Do it. */
    UPDATE periods.system_time_periods AS stp SET
        excluded_column_names = excluded_column_names
    WHERE stp.table_name = table_name;
END;
$function$;

/*
 * Begin to keep the history of a table which has a SYSTEM_TIME period.  Until
 * the transaction ends, others can read the table, but not write to it.
 *
 * All objects are in the schema of the table and get its owner.  Whoever may
 * SELECT from the table may read them.  The names below are derived from the
 * table's name if NULL.
 *
 * table_class:                     the table.
 * history_table_name:              the history table.  If it exists, it must
 *                                  have the same columns as the table, and the
 *                                  caller must own it.
 * view_name:                       a view of the current and historical rows.
 * function_as_of_name,
 * function_between_name,
 * function_between_symmetric_name,
 * function_from_to_name:           functions that stand in for FOR system_time
 *                                  AS OF, BETWEEN, BETWEEN SYMMETRIC and FROM
 *                                  ... TO.
 */
CREATE FUNCTION periods.add_system_versioning(
    table_class regclass,
    history_table_name name DEFAULT NULL,
    view_name name DEFAULT NULL,
    function_as_of_name name DEFAULT NULL,
    function_between_name name DEFAULT NULL,
    function_between_symmetric_name name DEFAULT NULL,
    function_from_to_name name DEFAULT NULL)
 RETURNS void
 LANGUAGE c
AS 'MODULE_PATHNAME', 'call_internal_function';

CREATE FUNCTION periods._add_system_versioning(
    caller oid,
    table_class regclass,
    history_table_name name,
    view_name name,
    function_as_of_name name,
    function_between_name name,
    function_between_symmetric_name name,
    function_from_to_name name)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO pg_catalog, pg_temp
AS
$function$
#variable_conflict use_variable
DECLARE
    schema_name name;
    table_name name;
    persistence "char";
    kind "char";
    period_row periods.periods;
    history_table_id oid;
    history_kind "char";
    different_columns text;
    problem text;
BEGIN
    IF table_class IS NULL THEN
        RAISE EXCEPTION 'no table name specified';
    END IF;

    /* Authorize and serialize this periods DDL operation */
    PERFORM periods._serialize(caller, table_class);

    /*
     * REFERENCES:
     *     SQL:2016 4.15.2.2
     *     SQL:2016 11.3 SR 2.3
     *     SQL:2016 11.3 GR 1.c
     *     SQL:2016 11.29
     */

    /* Already registered? SQL:2016 11.29 SR 5 */
    IF EXISTS (SELECT FROM periods.system_versioning AS r WHERE r.table_name = table_class) THEN
        RAISE EXCEPTION 'table already has SYSTEM VERSIONING';
    END IF;

    /* Must be a regular persistent base table. SQL:2016 11.29 SR 2 */

    SELECT n.nspname, c.relname, c.relpersistence, c.relkind
    INTO schema_name, table_name, persistence, kind
    FROM pg_catalog.pg_class AS c
    JOIN pg_catalog.pg_namespace AS n ON n.oid = c.relnamespace
    WHERE c.oid = table_class;

    IF kind <> 'r' THEN
        /*
         * The main reason partitioned tables aren't supported yet is simply
         * because I haven't put any thought into it.
         * Maybe it's trivial, maybe not.
         */
        IF kind = 'p' THEN
            RAISE EXCEPTION 'partitioned tables are not supported yet';
        END IF;

        RAISE EXCEPTION 'relation % is not a table', table_class;
    END IF;

    IF persistence <> 'p' THEN
        /*
         * We could probably accept unlogged tables if the history table is
         * also unlogged, but what's the point?
         */
        RAISE EXCEPTION 'table "%" must be persistent', table_class;
    END IF;

    /*
     * ALTER TABLE ... DISABLE TRIGGER takes this lock, too.  Without it, another
     * session could disable a trigger at the same time, and neither would notice
     * what the other does.
     */
    EXECUTE format('LOCK TABLE ONLY %s IN SHARE ROW EXCLUSIVE MODE', table_class);

    /* We need a SYSTEM_TIME period. SQL:2016 11.29 SR 4 */
    SELECT p.*
    INTO period_row
    FROM periods.periods AS p
    WHERE (p.table_name, p.period_name) = (table_class, 'system_time');

    IF NOT FOUND THEN
        RAISE EXCEPTION 'no period for SYSTEM_TIME found for table %', table_class;
    END IF;

    /* Get all of our "fake" infrastructure ready */
    history_table_name := coalesce(history_table_name, periods._choose_name(ARRAY[table_name], 'history'));
    view_name := coalesce(view_name, periods._choose_name(ARRAY[table_name], 'with_history'));
    function_as_of_name := coalesce(function_as_of_name, periods._choose_name(ARRAY[table_name], '_as_of'));
    function_between_name := coalesce(function_between_name, periods._choose_name(ARRAY[table_name], '_between'));
    function_between_symmetric_name := coalesce(function_between_symmetric_name, periods._choose_name(ARRAY[table_name], '_between_symmetric'));
    function_from_to_name := coalesce(function_from_to_name, periods._choose_name(ARRAY[table_name], '_from_to'));

    /*
     * Create the history table.  If it already exists we check that all the
     * columns match but otherwise we trust the user.  Perhaps the history
     * table was disconnected in order to change the schema (a case which is
     * not defined by the SQL standard).  Only regular tables can serve as
     * history tables for now; the rest of the machinery (privilege and
     * ownership maintenance, in particular) only handles those.
     */
    SELECT c.oid, c.relkind
    INTO history_table_id, history_kind
    FROM pg_catalog.pg_class AS c
    JOIN pg_catalog.pg_namespace AS n ON n.oid = c.relnamespace
    WHERE (n.nspname, c.relname) = (schema_name, history_table_name);

    IF FOUND THEN
        /*
         * We are about to reassign this table to the base table's owner, so the
         * caller has to own it already.  Otherwise owning any table lets you
         * take over any other table whose columns happen to line up.  This also
         * keeps another session from adding a period to it at the same time.
         */
        PERFORM periods._serialize(caller, history_table_id::regclass);

        IF history_kind <> 'r' THEN
            RAISE EXCEPTION 'history relation "%" must be a regular table', history_table_id::regclass;
        END IF;

        /* Don't allow any periods on the history table (this might be relaxed later) */
        IF EXISTS (SELECT FROM periods.periods AS p WHERE p.table_name = history_table_id) THEN
            RAISE EXCEPTION 'history tables for SYSTEM VERSIONING cannot have periods';
        END IF;

        /* All columns must have the same name, type and collation, but may be in another order */
        different_columns := periods._different_columns(table_class, history_table_id);
        IF different_columns IS NOT NULL THEN
            RAISE EXCEPTION 'base table "%" and history table "%" are not compatible',
                table_class, history_table_id::regclass
                USING DETAIL = format('These columns differ: %s.', different_columns);
        END IF;
    ELSE
        EXECUTE format('CREATE TABLE %1$I.%2$I (LIKE %1$I.%3$I)', schema_name, history_table_name, table_name);
        history_table_id := format('%I.%I', schema_name, history_table_name)::regclass;

        RAISE NOTICE 'history table "%" created for "%", be sure to index it properly',
            history_table_id::regclass, table_class;
    END IF;

    /* Create the "with history" view.  This one we do want to error out on if it exists. */
    EXECUTE format(
        /*
         * The query we really want here is
         *
         *     CREATE VIEW view_name AS
         *         TABLE table_name
         *         UNION ALL CORRESPONDING
         *         TABLE history_table_name
         *
         * but PostgreSQL doesn't support that syntax (yet), so we have to do
         * it manually.
         */
        'CREATE VIEW %1$I.%2$I AS SELECT %5$s FROM %1$I.%3$I UNION ALL SELECT %5$s FROM %1$I.%4$I',
        schema_name, view_name, table_name, history_table_name,
        (SELECT string_agg(quote_ident(a.attname), ', ' ORDER BY a.attnum)
         FROM pg_catalog.pg_attribute AS a
         WHERE a.attrelid = table_class
           AND a.attnum > 0
           AND NOT a.attisdropped
        ));

    /*
     * Create functions to simulate the system versioned grammar.  These must
     * be inlinable for any kind of performance.
     */
    EXECUTE format(
        $$
        CREATE FUNCTION %1$I.%2$I(timestamp with time zone)
         RETURNS SETOF %1$I.%3$I
         LANGUAGE sql
         STABLE
        AS %4$L
        $$, schema_name, function_as_of_name, view_name,
        format('SELECT * FROM %1$I.%2$I WHERE %3$I <= $1 AND %4$I > $1',
               schema_name, view_name, period_row.start_column_name, period_row.end_column_name));

    EXECUTE format(
        $$
        CREATE FUNCTION %1$I.%2$I(timestamp with time zone, timestamp with time zone)
         RETURNS SETOF %1$I.%3$I
         LANGUAGE sql
         STABLE
        AS %4$L
        $$, schema_name, function_between_name, view_name,
        format('SELECT * FROM %1$I.%2$I WHERE $1 <= $2 AND %4$I > $1 AND %3$I <= $2',
               schema_name, view_name, period_row.start_column_name, period_row.end_column_name));

    EXECUTE format(
        $$
        CREATE FUNCTION %1$I.%2$I(timestamp with time zone, timestamp with time zone)
         RETURNS SETOF %1$I.%3$I
         LANGUAGE sql
         STABLE
        AS %4$L
        $$, schema_name, function_between_symmetric_name, view_name,
        format('SELECT * FROM %1$I.%2$I WHERE %4$I > least($1, $2) AND %3$I <= greatest($1, $2)',
               schema_name, view_name, period_row.start_column_name, period_row.end_column_name));

    EXECUTE format(
        $$
        CREATE FUNCTION %1$I.%2$I(timestamp with time zone, timestamp with time zone)
         RETURNS SETOF %1$I.%3$I
         LANGUAGE sql
         STABLE
        AS %4$L
        $$, schema_name, function_from_to_name, view_name,
        format('SELECT * FROM %1$I.%2$I WHERE $1 < $2 AND %4$I > $1 AND %3$I < $2',
               schema_name, view_name, period_row.start_column_name, period_row.end_column_name));

    /* Register it */
    INSERT INTO periods.system_versioning (table_name, period_name, history_table_name, view_name,
                                           func_as_of, func_between, func_between_symmetric, func_from_to)
    VALUES (
        table_class,
        'system_time',
        format('%I.%I', schema_name, history_table_name),
        format('%I.%I', schema_name, view_name),
        format('%I.%I(timestamp with time zone)', schema_name, function_as_of_name),
        format('%I.%I(timestamp with time zone,timestamp with time zone)', schema_name, function_between_name),
        format('%I.%I(timestamp with time zone,timestamp with time zone)', schema_name, function_between_symmetric_name),
        format('%I.%I(timestamp with time zone,timestamp with time zone)', schema_name, function_from_to_name)
    );

    FOR problem IN
        SELECT periods._versioning_problems(ARRAY[table_class])
    LOOP
        RAISE EXCEPTION '%', problem;
    END LOOP;

    /* So far, the new objects belong to the extension's owner */
    PERFORM periods._sync_history_objects();
END;
$function$;

/*
 * Stop keeping the history of a table, and drop the view and the functions
 * which add_system_versioning() created.  Returns whether the table had SYSTEM
 * VERSIONING.
 *
 * table_name:    the table.  It may have been dropped already.
 * drop_behavior: whether to drop objects that depend on what is dropped here
 *                (CASCADE), or raise an error if there are any (RESTRICT).
 * purge:         whether to drop the history table and the SYSTEM_TIME period
 *                too.
 */
CREATE FUNCTION periods.drop_system_versioning(table_name regclass, drop_behavior periods.drop_behavior DEFAULT 'RESTRICT', purge boolean DEFAULT false)
 RETURNS boolean
 LANGUAGE c
AS 'MODULE_PATHNAME', 'call_internal_function';

CREATE FUNCTION periods._drop_system_versioning(caller oid, table_name regclass, drop_behavior periods.drop_behavior, purge boolean DEFAULT false)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO pg_catalog, pg_temp
AS $function$
#variable_conflict use_variable
DECLARE
    system_versioning_row periods.system_versioning;
    is_dropped boolean;
BEGIN
    IF table_name IS NULL THEN
        RAISE EXCEPTION 'no table name specified';
    END IF;

    /* Always serialize operations on our catalogs */
    PERFORM periods._serialize(caller, table_name);

    /*
     * REFERENCES:
     *     SQL:2016 4.15.2.2
     *     SQL:2016 11.3 SR 2.3
     *     SQL:2016 11.3 GR 1.c
     *     SQL:2016 11.30
     */

    /*
     * We need to delete our row first so that the DROP protection doesn't
     * block us.
     */
    DELETE FROM periods.system_versioning AS sv
    WHERE sv.table_name = table_name
    RETURNING * INTO system_versioning_row;

    IF NOT FOUND THEN
        RAISE NOTICE 'table % does not have SYSTEM VERSIONING', table_name;
        RETURN false;
    END IF;

    /*
     * Has the table been dropped?  If so, everything else is also dropped
     * except for the history table.
     */
    is_dropped := NOT EXISTS (SELECT FROM pg_catalog.pg_class AS c WHERE c.oid = table_name);

    IF NOT is_dropped THEN
        /* Drop the functions. */
        EXECUTE format('DROP FUNCTION %s %s', system_versioning_row.func_as_of::regprocedure, drop_behavior);
        EXECUTE format('DROP FUNCTION %s %s', system_versioning_row.func_between::regprocedure, drop_behavior);
        EXECUTE format('DROP FUNCTION %s %s', system_versioning_row.func_between_symmetric::regprocedure, drop_behavior);
        EXECUTE format('DROP FUNCTION %s %s', system_versioning_row.func_from_to::regprocedure, drop_behavior);

        /* Drop the "with_history" view. */
        EXECUTE format('DROP VIEW %s %s', system_versioning_row.view_name, drop_behavior);
    END IF;

    /*
     * SQL:2016 11.30 GR 2 says "Every row of T that corresponds to a
     * historical system row is effectively deleted at the end of the SQL-
     * statement." but we leave the history table intact in case the user
     * merely wants to make some DDL changes and hook things back up again.
     *
     * The purge parameter tells us that the user really wants to get rid of it
     * all.
     */
    IF NOT is_dropped AND purge THEN
        PERFORM periods._drop_system_time_period(caller, table_name, drop_behavior, purge);
        EXECUTE format('DROP TABLE %s %s', system_versioning_row.history_table_name, drop_behavior);
    END IF;

    RETURN true;
END;
$function$;

/*
 * Remove the SYSTEM_TIME period from a table.  Its columns stay.  Returns
 * whether the table had such a period.
 *
 * table_name:    the table.  It may have been dropped already.
 * drop_behavior: whether to remove SYSTEM VERSIONING first if the table has it
 *                (CASCADE), or raise an error (RESTRICT).
 * purge:         whether to drop the "start < end" constraint too, and with
 *                CASCADE also the history table.
 */
CREATE FUNCTION periods.drop_system_time_period(table_name regclass, drop_behavior periods.drop_behavior DEFAULT 'RESTRICT', purge boolean DEFAULT false)
 RETURNS boolean
 LANGUAGE c
AS 'MODULE_PATHNAME', 'call_internal_function';

CREATE FUNCTION periods._drop_system_time_period(caller oid, table_name regclass, drop_behavior periods.drop_behavior, purge boolean DEFAULT false)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO pg_catalog, pg_temp
AS
$function$
#variable_conflict use_variable
DECLARE
    period_name CONSTANT name := 'system_time';

    period_row periods.periods;
    system_time_period_row periods.system_time_periods;
    is_dropped boolean;
BEGIN
    IF table_name IS NULL THEN
        RAISE EXCEPTION 'no table name specified';
    END IF;

    /* Authorize and serialize this periods DDL operation */
    PERFORM periods._serialize(caller, table_name);

    /*
     * Has the table been dropped already?  This could happen if the period is
     * being dropped by the drop_protection event trigger or through a DROP
     * CASCADE.
     */
    is_dropped := NOT EXISTS (SELECT FROM pg_catalog.pg_class AS c WHERE c.oid = table_name);

    SELECT p.*
    INTO period_row
    FROM periods.periods AS p
    WHERE (p.table_name, p.period_name) = (table_name, period_name);

    IF NOT FOUND THEN
        RAISE NOTICE 'period % not found on table %', period_name, table_name;
        RETURN false;
    END IF;

    /* SYSTEM VERSIONING needs the period, so end SYSTEM VERSIONING first */
    IF EXISTS (
        SELECT FROM periods.system_versioning AS sv
        WHERE (sv.table_name, sv.period_name) = (table_name, period_name))
    THEN
        IF drop_behavior IS DISTINCT FROM 'CASCADE' THEN
            RAISE EXCEPTION 'table % has SYSTEM VERSIONING', table_name;
        END IF;
        PERFORM periods._drop_system_versioning(caller, table_name, drop_behavior, purge);
    END IF;

    /* Get rid of the triggers */
    DELETE FROM periods.system_time_periods AS stp
    WHERE (stp.table_name, stp.period_name) = (table_name, period_name)
    RETURNING stp.* INTO system_time_period_row;

    IF FOUND AND NOT is_dropped THEN
        EXECUTE format('ALTER TABLE %s DROP CONSTRAINT IF EXISTS %I', table_name, system_time_period_row.infinity_check_constraint);
        EXECUTE format('DROP TRIGGER IF EXISTS %I ON %s', system_time_period_row.generated_always_trigger, table_name);
        EXECUTE format('DROP TRIGGER IF EXISTS %I ON %s', system_time_period_row.write_history_trigger, table_name);
        EXECUTE format('DROP TRIGGER IF EXISTS %I ON %s', system_time_period_row.truncate_trigger, table_name);
    END IF;

    /* Remove from catalog */
    DELETE FROM periods.periods AS p
    WHERE (p.table_name, p.period_name) = (table_name, period_name);

    /*
     * Delete the bounds check constraint if purging, unless a recursive
     * call already removed this period.
     */
    IF FOUND AND NOT is_dropped AND purge THEN
        EXECUTE format('ALTER TABLE %s DROP CONSTRAINT IF EXISTS %I',
            table_name, period_row.bounds_check_constraint);
    END IF;

    RETURN true;
END;
$function$;

/*
 * Event trigger on sql_drop: clean up our catalogs if a table with a period was
 * dropped, and raise an error if something that a period or SYSTEM VERSIONING
 * needs was dropped.
 */
CREATE FUNCTION periods.drop_protection()
 RETURNS event_trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO pg_catalog, pg_temp
AS
$function$
#variable_conflict use_variable
DECLARE
    r record;
    table_name regclass;
BEGIN
    /* If one of our tables was dropped, remove references to it */
    FOR table_name IN
        SELECT p.table_name
        FROM periods.periods AS p
        JOIN pg_catalog.pg_event_trigger_dropped_objects() WITH ORDINALITY AS dobj
                ON dobj.objid = p.table_name
        WHERE dobj.object_type = 'table'
        ORDER BY dobj.ordinality
    LOOP
        /* The table is gone, so it doesn't matter who the caller is */
        PERFORM periods._drop_system_time_period(NULL, table_name, 'CASCADE', true);
    END LOOP;

    /*
     * Complain if the command dropped a part of a period.  It doesn't matter
     * whether it also added something else with the same name.
     * SQL:2016 11.23 SR 6
     */
    FOR r IN
        SELECT replace(part.object_type, 'table ', '') AS kind, part.name, p.table_name, part.reason
        FROM periods.periods AS p
        JOIN periods.system_time_periods AS stp ON (stp.table_name, stp.period_name) = (p.table_name, p.period_name)
        JOIN pg_catalog.pg_class AS c ON c.oid = p.table_name
        JOIN pg_catalog.pg_namespace AS n ON n.oid = c.relnamespace
        CROSS JOIN LATERAL (
            VALUES ('table column',     p.start_column_name,           'used in SYSTEM_TIME period'),
                   ('table column',     p.end_column_name,             'used in SYSTEM_TIME period'),
                   ('table constraint', p.bounds_check_constraint,     'used in SYSTEM_TIME period'),
                   ('table constraint', stp.infinity_check_constraint, 'used in SYSTEM_TIME period'),
                   ('trigger',          stp.generated_always_trigger,  'used in SYSTEM_TIME period'),
                   ('trigger',          stp.write_history_trigger,     'used in SYSTEM_TIME period'),
                   ('trigger',          stp.truncate_trigger,          'used in SYSTEM_TIME period')
            UNION ALL
            SELECT 'table column', u.name, 'excluded from SYSTEM VERSIONING'
            FROM unnest(stp.excluded_column_names) AS u (name)
        ) AS part (object_type, name, reason)
        JOIN pg_catalog.pg_event_trigger_dropped_objects() WITH ORDINALITY AS dobj
                ON (dobj.object_type, dobj.address_names) = (part.object_type, ARRAY[n.nspname, c.relname, part.name]::text[])
        ORDER BY dobj.ordinality
    LOOP
        RAISE EXCEPTION 'cannot drop % "%" on table "%" because it is %',
            r.kind, r.name, r.table_name, r.reason;
    END LOOP;

    /* Complain if the command dropped a history object */
    FOR r IN
        SELECT dobj.object_type, dobj.object_identity, sv.table_name
        FROM periods.system_versioning AS sv
        JOIN pg_catalog.pg_event_trigger_dropped_objects() WITH ORDINALITY AS dobj
                ON (dobj.object_type = 'table' AND dobj.objid = sv.history_table_name)
                OR (dobj.object_type = 'view'  AND dobj.objid = sv.view_name)
                OR (dobj.object_type = 'function' AND
                    dobj.object_identity = ANY (ARRAY[sv.func_as_of, sv.func_between, sv.func_between_symmetric, sv.func_from_to]))
        ORDER BY dobj.ordinality
    LOOP
        RAISE EXCEPTION 'cannot drop % "%" because it is used in SYSTEM VERSIONING for table "%"',
            r.object_type, r.object_identity, r.table_name;
    END LOOP;
END;
$function$;

/*
 * Event trigger on ddl_command_end: update our catalogs if something that they
 * refer to by name was renamed, or raise an error if that is impossible.
 *
 * Whatever they refer to by reg* type follows a rename by itself.  Otherwise,
 * a name of ours that is gone tells us that there was a rename, and we look for
 * an object with the right definition.
 *
 * pg_get_constraintdef() waits if another transaction has altered the table.  So
 * call it only for a table with a name that is gone.  Normally, this session has
 * just renamed something there, and has locked the table already.  Any DDL
 * command in the database runs this function, and must not wait for transactions
 * that work on unrelated tables.
 */
CREATE FUNCTION periods.rename_following()
 RETURNS event_trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO pg_catalog, pg_temp
AS
$function$
#variable_conflict use_variable
DECLARE
    r record;
BEGIN
    /* A read-only transaction can run REINDEX, but nothing that renames */
    IF current_setting('transaction_read_only')::boolean THEN
        RETURN;
    END IF;

    ---
    --- periods
    ---

    /* Find the start and end columns through the bounds check constraint */
    FOR r IN
        SELECT p.table_name, u.column_name, p.bounds_check_constraint
        FROM periods.periods AS p
        JOIN pg_catalog.pg_class AS c ON c.oid = p.table_name
        CROSS JOIN LATERAL unnest(ARRAY[p.start_column_name, p.end_column_name]) AS u (column_name)
        WHERE NOT EXISTS (
            SELECT FROM pg_catalog.pg_attribute AS a
            WHERE (a.attrelid, a.attname) = (p.table_name, u.column_name))
    LOOP
        UPDATE periods.periods AS p
        SET start_column_name = sa.attname,
            end_column_name = ea.attname
        FROM pg_catalog.pg_constraint AS c
        JOIN pg_catalog.pg_attribute AS sa ON sa.attrelid = c.conrelid AND sa.attnum = ANY (c.conkey)
        JOIN pg_catalog.pg_attribute AS ea ON ea.attrelid = c.conrelid AND ea.attnum = ANY (c.conkey)
        WHERE p.table_name = r.table_name
          AND (c.conrelid, c.conname) = (r.table_name, r.bounds_check_constraint)
          AND pg_catalog.pg_get_constraintdef(c.oid) = format('CHECK ((%I < %I))', sa.attname, ea.attname);

        IF NOT FOUND THEN
            RAISE EXCEPTION 'cannot rename column "%" on table "%" because the constraint "%" of its SYSTEM_TIME period is missing',
                r.column_name, r.table_name, r.bounds_check_constraint;
        END IF;
    END LOOP;

    /* Conversely, find the bounds check constraint through the columns */
    FOR r IN
        SELECT p.table_name, format('CHECK ((%I < %I))', p.start_column_name, p.end_column_name) AS definition
        FROM periods.periods AS p
        WHERE NOT EXISTS (
            SELECT FROM pg_catalog.pg_constraint AS c
            WHERE (c.conrelid, c.conname) = (p.table_name, p.bounds_check_constraint))
    LOOP
        UPDATE periods.periods AS p
        SET bounds_check_constraint = c.conname
        FROM pg_catalog.pg_constraint AS c
        WHERE p.table_name = r.table_name
          AND (c.conrelid, c.contype) = (r.table_name, 'c')
          AND pg_catalog.pg_get_constraintdef(c.oid) = r.definition;
    END LOOP;

    ---
    --- system_time_periods
    ---

    /* The definition must be the one that add_system_time_period() uses */
    FOR r IN
        SELECT p.table_name, format('CHECK ((%I = ''infinity''::timestamp with time zone))', p.end_column_name) AS definition
        FROM periods.periods AS p
        JOIN periods.system_time_periods AS stp ON (stp.table_name, stp.period_name) = (p.table_name, p.period_name)
        WHERE NOT EXISTS (
            SELECT FROM pg_catalog.pg_constraint AS c
            WHERE (c.conrelid, c.conname) = (stp.table_name, stp.infinity_check_constraint))
    LOOP
        UPDATE periods.system_time_periods AS stp
        SET infinity_check_constraint = c.conname
        FROM pg_catalog.pg_constraint AS c
        WHERE stp.table_name = r.table_name
          AND (c.conrelid, c.contype) = (r.table_name, 'c')
          AND pg_catalog.pg_get_constraintdef(c.oid) = r.definition;
    END LOOP;

    /* The triggers can be found through their functions */
    UPDATE periods.system_time_periods AS stp
    SET generated_always_trigger = t.tgname
    FROM pg_catalog.pg_trigger AS t
    WHERE (t.tgrelid, t.tgfoid) = (stp.table_name, 'periods.generated_always_as_row_start_end()'::regprocedure)
      AND NOT EXISTS (
        SELECT FROM pg_catalog.pg_trigger AS _t
        WHERE (_t.tgrelid, _t.tgname) = (stp.table_name, stp.generated_always_trigger));

    UPDATE periods.system_time_periods AS stp
    SET write_history_trigger = t.tgname
    FROM pg_catalog.pg_trigger AS t
    WHERE (t.tgrelid, t.tgfoid) = (stp.table_name, 'periods.write_history()'::regprocedure)
      AND NOT EXISTS (
        SELECT FROM pg_catalog.pg_trigger AS _t
        WHERE (_t.tgrelid, _t.tgname) = (stp.table_name, stp.write_history_trigger));

    UPDATE periods.system_time_periods AS stp
    SET truncate_trigger = t.tgname
    FROM pg_catalog.pg_trigger AS t
    WHERE (t.tgrelid, t.tgfoid) = (stp.table_name, 'periods.truncate_system_versioning()'::regprocedure)
      AND NOT EXISTS (
        SELECT FROM pg_catalog.pg_trigger AS _t
        WHERE (_t.tgrelid, _t.tgname) = (stp.table_name, stp.truncate_trigger));

    /*
     * We can't reliably find out what a column was renamed to, so just error
     * out in this case.
     */
    FOR r IN
        SELECT stp.table_name, u.column_name
        FROM periods.system_time_periods AS stp
        CROSS JOIN LATERAL unnest(stp.excluded_column_names) AS u (column_name)
        WHERE NOT EXISTS (
            SELECT FROM pg_catalog.pg_attribute AS a
            WHERE (a.attrelid, a.attname) = (stp.table_name, u.column_name))
    LOOP
        RAISE EXCEPTION 'cannot drop or rename column "%" on table "%" because it is excluded from SYSTEM VERSIONING',
            r.column_name, r.table_name;
    END LOOP;
END;
$function$;

/*
 * Event trigger on ddl_command_end: raise an error if a command broke something
 * that periods or SYSTEM VERSIONING rely on, and make the history objects follow
 * the owner, the SELECT privileges and the row-level security of their tables.
 */
CREATE FUNCTION periods.health_checks()
 RETURNS event_trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO pg_catalog, pg_temp
AS
$function$
#variable_conflict use_variable
DECLARE
    r record;
    problem text;
BEGIN
    /* Make sure that all of our tables are still persistent */
    FOR r IN
        SELECT p.table_name
        FROM periods.periods AS p
        JOIN pg_catalog.pg_class AS c ON c.oid = p.table_name
        WHERE c.relpersistence <> 'p'
    LOOP
        RAISE EXCEPTION 'table "%" must remain persistent because it has periods',
            r.table_name;
    END LOOP;

    /* A period's columns must stay NOT NULL; everything else assumes that */
    FOR r IN
        SELECT p.table_name, p.period_name, u.column_name
        FROM periods.periods AS p
        CROSS JOIN LATERAL unnest(ARRAY[p.start_column_name, p.end_column_name]) AS u (column_name)
        JOIN pg_catalog.pg_attribute AS a ON (a.attrelid, a.attname) = (p.table_name, u.column_name)
        WHERE NOT a.attnotnull
    LOOP
        RAISE EXCEPTION 'cannot drop NOT NULL from column "%" of table "%" because it is part of the period "%"',
            r.column_name, r.table_name, r.period_name;
    END LOOP;

    /* The history tables must stay persistent, too */
    FOR r IN
        SELECT sv.history_table_name AS table_name
        FROM periods.system_versioning AS sv
        JOIN pg_catalog.pg_class AS c ON c.oid = sv.history_table_name
        WHERE c.relpersistence <> 'p'
    LOOP
        RAISE EXCEPTION 'history table "%" must remain persistent because it is used in SYSTEM VERSIONING',
            r.table_name;
    END LOOP;

    /*
     * Check that our system versioning functions are still here.  Their
     * names are stored schema-qualified, so they resolve under any path.
     */
    FOR r IN
        SELECT *
        FROM periods.system_versioning AS sv
        CROSS JOIN LATERAL UNNEST(ARRAY[sv.func_as_of, sv.func_between, sv.func_between_symmetric, sv.func_from_to]) AS u (fn)
        WHERE pg_catalog.to_regprocedure(u.fn) IS NULL
    LOOP
        RAISE EXCEPTION 'cannot drop or rename function "%" because it is used in SYSTEM VERSIONING for table "%"',
            r.fn, r.table_name;
    END LOOP;

    /*
     * While a dump is being restored, leave the history objects alone.  The dump
     * has the right privileges for each of them, but one command after another,
     * and pg_restore --jobs runs several of those at the same time.  pg_dump and
     * pg_restore both turn these settings off, which are on by default.
     */
    IF NOT current_setting('check_function_bodies')::boolean
       AND NOT current_setting('row_security')::boolean
    THEN
        RETURN;
    END IF;

    /* We can't change anything in a read-only transaction, which can run REINDEX */
    IF current_setting('transaction_read_only')::boolean THEN
        RETURN;
    END IF;

    /*
     * Reject a command after which the history would be incomplete.  Look only at
     * the tables that the command is about, those that inherit from them, and
     * those that were created with OF and the composite type that the command is
     * about.  Another table can have had such a problem since before version
     * 8.0.0, and that must not make every command fail.
     */
    FOR problem IN
        WITH RECURSIVE
        altered (table_id) AS (
            SELECT coalesce(t.tgrelid, ddl.objid)
            FROM pg_catalog.pg_event_trigger_ddl_commands() AS ddl
            LEFT JOIN pg_catalog.pg_trigger AS t
                    ON ddl.classid = 'pg_catalog.pg_trigger'::regclass AND t.oid = ddl.objid
            WHERE ddl.classid IN ('pg_catalog.pg_class'::regclass, 'pg_catalog.pg_trigger'::regclass)
            UNION
            SELECT i.inhrelid
            FROM altered AS a
            JOIN pg_catalog.pg_inherits AS i ON i.inhparent = a.table_id
        )
        SELECT periods._versioning_problems(ARRAY(
            SELECT sv.table_name
            FROM periods.system_versioning AS sv
            JOIN pg_catalog.pg_class AS c ON c.oid IN (sv.table_name, sv.history_table_name)
            LEFT JOIN pg_catalog.pg_type AS ty ON ty.oid = c.reloftype
            WHERE c.oid IN (TABLE altered)
               OR ty.typrelid IN (TABLE altered)))
    LOOP
        RAISE EXCEPTION '%', problem
            USING HINT = 'In one transaction, call periods.drop_system_versioning(), run this command, correct whatever still causes this error, and call periods.add_system_versioning().';
    END LOOP;

    /*
     * Leave the history objects alone until the end of an extension's script.
     * PostgreSQL takes the privileges which are granted in there for a part of
     * the extension, and pg_dump then leaves them out.
     */
    IF periods._in_extension_script() THEN
        RETURN;
    END IF;

    /* Reject GRANT and REVOKE commands that name a history object and disagree with its table */
    FOR r IN
        SELECT wp.*, replace(wp.privilege, 'EXECUTE', 'SELECT') AS table_privilege
        FROM pg_catalog.pg_event_trigger_ddl_commands() AS ddl
        JOIN periods._wrong_privileges() AS wp ON wp.object_id = ANY (periods._grant_targets(ddl.command))
        ORDER BY wp.object_name, wp.privilege, wp.grantee
    LOOP
        IF NOT r.is_granted THEN
            RAISE EXCEPTION 'cannot revoke % directly from "%", revoke % from "%" instead',
                r.privilege, r.object_name, r.table_privilege, r.table_name;
        ELSIF starts_with(r.table_privilege, 'SELECT') THEN
            RAISE EXCEPTION 'cannot grant % directly to "%"; grant % to "%" instead',
                r.privilege, r.object_name, r.table_privilege, r.table_name;
        ELSE
            RAISE EXCEPTION 'cannot grant % to "%"; history objects are read-only',
                replace(r.privilege, 'GRANT OPTION FOR', 'the grant option for'), r.object_name;
        END IF;
    END LOOP;

    PERFORM periods._sync_history_objects();
END;
$function$;

REVOKE EXECUTE ON FUNCTION
    periods._add_system_time_period(oid, regclass, name, name, name, name, name, name, name, name[]),
    periods._add_system_versioning(oid, regclass, name, name, name, name, name, name),
    periods._choose_name(text[], text, text, integer),
    periods._different_columns(regclass, regclass),
    periods._drop_system_time_period(oid, regclass, periods.drop_behavior, boolean),
    periods._drop_system_versioning(oid, regclass, periods.drop_behavior, boolean),
    periods._execute_as_owner(regclass, text),
    periods._grant_targets(pg_ddl_command),
    periods._in_extension_script(),
    periods._require_table_owner(oid, regclass),
    periods._serialize(oid, regclass),
    periods._set_system_time_period_excluded_columns(oid, regclass, name[]),
    periods._sync_history_objects(),
    periods._versioning_problems(regclass[]),
    periods._wrong_privileges()
FROM PUBLIC;

CREATE EVENT TRIGGER periods_drop_protection ON sql_drop EXECUTE FUNCTION periods.drop_protection();
CREATE EVENT TRIGGER periods_rename_following ON ddl_command_end EXECUTE FUNCTION periods.rename_following();
CREATE EVENT TRIGGER periods_health_checks ON ddl_command_end EXECUTE FUNCTION periods.health_checks();
