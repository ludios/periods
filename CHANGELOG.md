# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/).

## [Unreleased]

Version 8.0.0.  Databases at 7.0.0 get it with `ALTER EXTENSION periods UPDATE`.

### Removed

  - Support for PostgreSQL 17.

  - Application time: every period other than SYSTEM_TIME, and the unique keys,
    foreign keys, `FOR PORTION OF` views and predicates that this extension had
    for them.  Use PostgreSQL 18's `WITHOUT OVERLAPS` and `PERIOD` keys on a
    range column, which also work on tables with SYSTEM VERSIONING.  PostgreSQL
    18 and 19 don't have `FOR PORTION OF`.

    The upgrade fails, and changes nothing, if the database still has any such
    period, key or view, or a view that calls one of the predicate functions.

    These functions are gone: `add_period()`, `drop_period()`,
    `add_unique_key()`, `drop_unique_key()`, `add_foreign_key()`,
    `drop_foreign_key()`, `add_for_portion_view()`, `drop_for_portion_view()`,
    `contains()`, `equals()`, `overlaps()`, `precedes()`, `succeeds()`,
    `immediately_precedes()` and `immediately_succeeds()`.  In place of
    `add_period(…, 'system_time', …)` and `drop_period(…, 'system_time', …)`,
    call `add_system_time_period()` and `drop_system_time_period()`.

  - The dependency on `btree_gist`.  An upgrade leaves that extension installed.

### Changed

  - `add_system_time_period()` rejects a table that is the history table of
    another one, as `add_period()` did.

  - Only the extension's owner may call the functions in the schema `periods`
    whose name starts with `_`.

  - A command fails if it makes the columns of a table with SYSTEM VERSIONING
    differ from those of its history table in name, type, type modifier or
    collation, for example `ALTER TABLE … ADD COLUMN`.  Previously, the history
    silently lacked an added column, and after a rename, `UPDATE` and `DELETE`
    failed if they had to write history.  In one transaction, call
    `drop_system_versioning()`, alter both tables, and call
    `add_system_versioning()`.

  - A command fails if it disables or replaces one of the extension's triggers on
    a table with SYSTEM VERSIONING, for example `ALTER TABLE … DISABLE TRIGGER
    ALL`.  Previously, that could silently end the recording of history.

    The upgrade warns about each table that has one of these two problems
    already.  After that, commands such as `ALTER TABLE` fail for such a table
    unless they correct all of its problems.

  - `add_system_versioning()` waits for open transactions that have written to the
    table, and other sessions can't write to it until the transaction ends.

  - Rules and statement-level `INSERT` triggers on a history table no longer
    apply when an `UPDATE` or `DELETE` writes to it.  Row-level triggers do.

  - The commands with which the extension keeps the owner, privileges and
    row-level security of history objects in step with their table don't fire
    event triggers.

  - A history table must be a regular table.  `add_system_versioning()` demands
    that since 7.0.0.  If a database still uses a partitioned history table that
    an older version accepted, `UPDATE` and `DELETE` on its table fail as soon as
    the new library is installed.

### Security

  - When the extension adds a row to a history table, the functions in the
    triggers, constraints and indexes of that table run as its owner, unless they
    are `SECURITY DEFINER`.  So do its `TRUNCATE` triggers when it is truncated
    together with its table.  Previously, they ran as the extension's owner.  So
    any role that could create a table could become superuser.

  - `add_system_time_period()` changes the columns of a table with the privileges
    of the table's owner.  Previously, it did that with those of the extension's
    owner.  If a period column was nullable, that called functions in the
    table's `CHECK` constraints.  So any role that could create a table could
    become superuser.

  - The functions that add, change or drop periods and SYSTEM VERSIONING check
    the privileges of the role that calls them (`current_user`), as `ALTER TABLE`
    does.  7.0.0 checked the role of the session.  So if a superuser analyzed a
    table that had an index on a function, that function could remove the SYSTEM
    VERSIONING of any table.  Conversely, a `SECURITY DEFINER` function that
    belongs to the owner of a table may now call them for that table.  They also
    check the current owner of the table.  Previously, a `REPEATABLE READ`
    transaction of a former owner could still use them.

  - If a table has row-level security, its history table has it too, and the view
    applies the policies of both tables to the role that uses it.  Previously, a
    role that could see only some rows of the table could read all of them, old
    and current, through the view, and all old ones in the history table.  The
    history table needs policies of its own: until it has some, only roles that
    bypass row-level security see its rows.  The upgrade warns about each history
    table for which it turns row-level security on.

  - `GRANT` and `REVOKE` on a table with SYSTEM VERSIONING treat the name of a
    role as a name.  Previously, they pasted it into a command that ran with the
    privileges of the extension's owner.  So a role with `CREATEROLE` could
    become superuser, and a role like `"app-user"` couldn't get access.

### Fixed

  - A `GRANT` or `REVOKE` no longer fails because of the privileges on a table
    that it isn't about.  That happened, for example, after a `GRANT SELECT` on a table with SYSTEM
    VERSIONING to a superuser, or to a role that could read the table already
    through another role.  The privileges on the history objects now follow
    those on the table exactly, also after `DROP OWNED`.

  - Privileges on single columns count, too.  Whoever may read only some columns
    of a table with SYSTEM VERSIONING may read the same columns of its history
    table and view.  Previously, such a role couldn't read the history, but the
    history table accepted a `GRANT UPDATE` on a column.  The upgrade revokes
    each privilege on a column of a history table or view that the role doesn't
    have on the column of the table.

  - Restoring a dump of version 8.0.0 no longer fails at `GRANT` and `REVOKE`
    commands.  `pg_restore --jobs` no longer loses the rows of the extension's
    own tables, which don't have foreign keys anymore.

  - A `REPEATABLE READ` or `SERIALIZABLE` transaction that began before a table
    got SYSTEM VERSIONING, and changes its rows after that, writes history.
    Previously, the old rows were lost.

  - The functions that change periods or SYSTEM VERSIONING fail with a
    serialization error in a `REPEATABLE READ` or `SERIALIZABLE` transaction that
    doesn't see the last such change of the same table.

  - DDL no longer waits for transactions that have altered an unrelated table
    with a period.  Previously, even `CREATE TEMP TABLE` waited, and two such
    transactions could deadlock.

  - A `DROP` no longer fails because a constraint or trigger of a period is
    missing that another command dropped.  Previously, that made every `DROP` in
    the database fail, and the period couldn't be removed either.

  - Renaming the start or end column of a period fails if the period's `start <
    end` constraint is missing.  Previously, the rename succeeded, and after that
    every write to the table failed.

  - The start or end column of a period can no longer be dropped by an `ALTER
    TABLE` that adds a constraint with the same name as the period's.

  - A table can no longer become a history table and get a period of its own if
    two sessions do that at the same time.

  - `add_system_time_period()` validates a `NOT NULL` constraint of the start or
    end column that is `NOT VALID`.  Previously, it accepted rows with a NULL
    there, and a later `UPDATE` or `DELETE` of such a row failed.

  - A renamed infinity check of a period on `date` or `timestamp` columns is
    recognized.

  - The history has the values of virtual generated columns.  Previously, they
    were NULL there.  The upgrade doesn't change existing rows.

  - An `UPDATE` of only excluded columns no longer fails if a stored generated
    column depends on one of them, or if it makes PostgreSQL store another
    column out of line.

## [7.0.0] – 2026-08-30

New extension SQL version 7.0.0; existing 1.2 installations get the fixes with
`ALTER EXTENSION periods UPDATE`.  The version number jumps well past upstream's
so that this fork's releases can never collide with anything
[xocolatl/periods](https://github.com/xocolatl/periods) publishes later; the
extension keeps its name so that existing installations upgrade in place.

### Security

  - `add_system_versioning()` no longer allows SQL injection through a
    SYSTEM_TIME period's start/end column names.  The generated temporal helper
    functions (`…__as_of`, `…__between`, `…__between_symmetric`, `…__from_to`)
    embedded those column names with `%I` inside a single-quoted function-body
    literal; a name containing a single quote (combined with
    `check_function_bodies = off`) could run arbitrary statements as the
    `SECURITY DEFINER` owner.  The bodies are now built with an inner `format()`
    and embedded via `%L`.

  - All 19 `SECURITY DEFINER` functions now run with
    `SET search_path = pg_catalog, pg_temp`.  Without it every unqualified name
    in them — including calls to built-ins such as `lower(period_name)` — was
    resolved through the *caller's* `search_path`.  PostgreSQL prefers an exact
    argument-type match over one reached by coercion, so a caller who could
    create a function in any schema on their own path could shadow one of those
    calls and have it run with the definer's (typically the superuser's)
    privileges.  Naming `pg_temp` explicitly, and last, closes a second route:
    left unnamed it is searched *ahead* of `pg_catalog` for relation names, so a
    plain temporary view called `pg_class` captured the catalog reads inside
    `health_checks()`, and evaluating its target list ran the attacker's
    expressions as the definer.  No privilege at all was needed for that one.

    The last 34 bare references to `pg_class`, `pg_proc`, `pg_attribute`,
    `pg_constraint`, `pg_namespace` and `pg_authid` are now schema-qualified as
    well, so that route stays closed even without the pinned path.

    The bounds check `add_period()` creates now names the range subtype's own
    "less than" operator, schema-qualified when the pinned path does not make it
    visible, so a range type over a user-defined subtype still works;
    `rename_following()` rebuilds the same text through the same helper, so the
    two continue to agree.

    User-visible consequence: `regclass` and `regprocedure` values interpolated
    into messages now render schema-qualified, so `table "dp"` reads
    `table "public.dp"`.

  - The DDL entry points now require the caller to be able to act as the owner
    of the table they are given.  They are `SECURITY DEFINER` and executable by
    `PUBLIC`, and previously performed no authorization at all: any role could
    add periods (and with them `CHECK` constraints and `SET NOT NULL`), add
    SYSTEM_TIME — which *adds two columns* — switch on SYSTEM VERSIONING, and
    tear any of it down again, on a table it had no privilege on whatsoever.

    Three routes needed more than the table argument: `add_foreign_key()` puts
    triggers on the *referenced* table and now requires `REFERENCES` on the
    referenced key columns, as a plain `FOREIGN KEY` does;
    `drop_foreign_key(NULL, key)` names no table and now authorizes per key,
    accepting either end's owner (which is what keeps
    `drop_unique_key(… 'CASCADE')` working across owners); and
    `add_system_versioning()` would adopt an existing history table with a
    matching column layout and `ALTER TABLE … OWNER TO` it, so owning any table
    let you take over any other table whose columns lined up.

    The role being authorized is the one the session is acting as, ignoring
    `SECURITY DEFINER` frames — a new `periods._outer_user()` over PostgreSQL's
    `GetOuterUserId()`.  `current_user` is by then the definer, and
    `session_user` cannot see a `SET ROLE`.  PostgreSQL does not expose the
    *immediate* caller's identity inside a definer frame, so if you wrap a
    `periods` call in your own `SECURITY DEFINER` function the check sees
    whoever called your wrapper, not your wrapper's owner.

    `drop_for_portion_view(NULL, NULL)` means "drop the views everywhere", so it
    authorizes every view it is about to remove rather than relying on the table
    argument.  `drop_foreign_key()` stops checking once either end of the key has
    been dropped, since that is the `sql_drop` event trigger clearing up after a
    table whose owner we can no longer ask about.

    `EXECUTE` is deliberately still granted to `PUBLIC`: these functions are
    meant to be used by ordinary table owners.

  - `add_unique_key()` and `rename_following()` no longer pass a period's
    `range_type` through `%I`.  A `regtype` already renders as a finished
    identifier, quoted or schema-qualified as needed, so `%I` quoted it a second
    time and any range type outside `pg_catalog`, or with a name needing quotes,
    failed to get an exclusion constraint.

  - The SYSTEM_TIME period's own start/end columns can no longer be named in
    `excluded_column_names`.  Excluding a bound column disabled both the
    `GENERATED ALWAYS` enforcement and the history write for updates touching
    only that column, letting anyone with UPDATE privilege forge row-start
    timestamps without leaving history.  Both SQL entry points now reject the
    period columns, and the C triggers ignore such catalog entries outright —
    also covering rows written by older versions or restored from dumps.

### Removed

  - Support for PostgreSQL releases before 17.  Fresh installations of 7.0.0
    rely on `CREATE EXTENSION` applying the base 1.2 script plus the update
    script, and each regression test has a single expected output, verified on
    17 and 18.

### Added

  - New regression test file `bugfixes` covering everything below.

  - `FOR PORTION OF` updates now work on tables whose primary key does not
    regenerate itself (e.g. a temporal `PRIMARY KEY (id, start, end)`), and on
    tables with array or composite columns — including updating such columns
    through the view.  Columns the edit leaves alone are copied as they are
    (an `hstore` column, or a non-1-based array, no longer gets in the way);
    an array assigned through the view loses lower bounds other than 1 in the
    re-inserted slices (JSON carries none).

### Fixed

  - `drop_period()` of an application-time period no longer tears down the
    table's `system_time` triggers and SYSTEM VERSIONING machinery.

  - `FOR PORTION OF` works on a table with a temporal unique key.  The slices
    were inserted before the edited row was shrunk to the portion, so the
    first slice overlapped it and the key's exclusion constraint, which is not
    deferrable, rejected it.  The row is shrunk first now.

  - `rename_following()` re-discovers a period's bounds constraint by looking
    only at the columns the constraint references (`conkey`), instead of
    testing every pair of the table's columns; on a database with a few wide
    period tables that cross join had cost every DDL statement seconds.

  - Temporal foreign keys now prevent deleting or updating a referenced row
    while a child's period lies strictly inside the removed interval
    (issue #27); previously only children *containing* the whole interval
    were detected, so such parents could be changed and the children silently
    orphaned.

  - Temporal foreign keys where the referencing and referenced columns have
    the same name work now.  The coverage query correlated the key columns
    without table qualification, so `id = id` degenerated into a tautology:
    orphans of other keys could be accepted and valid rows were spuriously
    rejected.  FK violations also report SQLSTATE 23503 (foreign_key_violation)
    instead of P0001.

  - `FOR PORTION OF` updates: the edited row is matched by its primary key
    only.  It used to be matched on the columns of *every* constraint, so a
    NULL in any CHECK/UNIQUE/FOREIGN KEY-constrained column made the UPDATE
    silently do nothing while still inserting the leftover slices.

  - The `insert_into_history` plan cache re-plans exactly when the history
    table's qualified name (or row type) changes.  An inverted comparison made
    it re-plan on every history write, leaking one cached plan per write, and
    run a stale plan after the history table changed both schema and name.

  - `drop_protection` now guards the periods' bounds `CHECK` constraints, and
    `health_checks` re-enforces `NOT NULL` on period bound columns.

  - `drop_period(..., purge => true)` purges cleanly: for `system_time` with
    active versioning it no longer fails on a doubly-dropped constraint, and a
    bounds constraint shared by two periods survives until the last one is
    purged.

  - `TRUNCATE` now works on versioned tables whose history table has a
    schema-qualified name longer than 63 bytes.

  - `add_system_versioning()` and `health_checks()` no longer double-quote
    role names: a table owned by a role whose name needs quoting (mixed case,
    spaces) can get system versioning, and ownership realignment after
    `ALTER TABLE ... OWNER TO` works for such roles (issue #14).  The
    grant-propagation loop also learned to spell PUBLIC — which `aclexplode()`
    reports as OID 0 — instead of emitting `GRANT ... TO owner, -`, so a base
    table with `GRANT SELECT TO PUBLIC` can be versioned.

  - `add_system_time_period()` no longer refuses column names merely because
    a temporal unique key on some *other* table uses the same names as scalar
    key columns; the collision check is scoped to the table getting the
    period.

  - `add_foreign_key()` validates its arguments up front: the unimplemented
    `MATCH PARTIAL` and `CASCADE`/`SET NULL`/`SET DEFAULT` actions, NULL
    match/action parameters, an empty referencing-column list, and
    referencing/referenced column-count mismatches are rejected with clear
    errors.  They used to surface later as catalog constraint violations,
    'null values cannot be formatted as an SQL identifier', or — for
    `MATCH PARTIAL` — a deferred trigger exploding at COMMIT once a
    partially-NULL key arrived.  A SYSTEM_TIME column in the referencing list
    is reported as '... must not be part of foreign keys' instead of the
    misworded UNIQUE-keys message.

  - `add_period(..., 'system_time')` forwards `bounds_check_constraint` to
    `add_system_time_period()` instead of silently ignoring it, and rejects a
    supplied `range_type` (SYSTEM_TIME derives the range type from the column
    datatype).

  - `add_system_versioning()` refuses to adopt a pre-existing history
    *relation* that is not a regular table, with a clear message; a view used
    to produce a misleading "not compatible" error and a materialized view a
    'REVOKE ALL ON ERROR ...' syntax error.

  - `health_checks()` names the actual history table in its persistence
    error instead of the base table, and gives the real reason (it is used in
    SYSTEM VERSIONING; history tables never have periods).

  - `FOR PORTION OF` updates work for period datatypes with strict input
    parsers (e.g. a range over `uuid`): the endpoint comparisons and the row
    filter no longer leak JSON string quoting into SQL literals.  Datetime
    subtypes only ever worked because their parsers skip double quotes.
    Setting a portion bound to NULL raises 'portion bounds cannot be NULL'
    instead of a nonsense cast error.  A `jsonb` period subtype keeps its
    native JSON rendering (string endpoints stay quoted); a JSON-null bound
    is rejected with the same clean error, since the slice machinery cannot
    represent a jsonb null.  Container subtypes (arrays, `hstore`) remain
    unsupported in `FOR PORTION OF`, as before.

## [1.2] – 2020-09-21

### Added

  - Add Access Control to prevent users from modifying the history.  Only the table owner
    and superusers can do this because we can't prevent it.

  - Compatibility with PostgreSQL 13

### Fixed

  - Use SPI to insert into the history table.  They previous way of doing it didn't
    update the indexes, leading to wrong results depending on the execution plan.

    Users must REINDEX all indexes on history tables.

  - Ensure all of our functions are `SECURITY DEFINER`.

  - Ensure ownership of history and for-portion objects follow the main table's owner.

  - Quote all identifiers when building queries.

  - Don't use `regprocedure` in our catalogs, they prevent `pg_upgrade` from working.
    This reduces functionality a little but, but not being able to upgrade is a
    showstopper.

## [1.1] – 2020-02-05

### Added

  - Add support for excluded columns. These are columns for which
    updates do not cause `GENERATED ALWAYS AS ROW START` to change, and
    historical rows will not be generated.

    This is not in the standard, but was requested by several people.

  - Cache some query plans in the C code.

  - Describe the proper way to `ALTER` a table with `SYSTEM VERSIONING`.

### Fixed

  - Match columns in the main table and the history table by name.  This was an
    issue if either of the tables had dropped columns.

  - Use the main table's tuple descriptor when there is no mapping necessary with the
    history table's tuple descriptor (see previous item).  This works around PostgreSQL
    bug #16242 where missing attributes are not considered when detecting differences.

## [1.0] – 2019-08-25

### Added

  - Initial release. Supports all features of the SQL Standard
    concerning periods and `SYSTEM VERSIONING`.

[Unreleased]: https://github.com/xocolatl/periods/compare/v1.2...HEAD
[1.2]: https://github.com/xocolatl/periods/compare/v1.1...v1.2
[1.1]: https://github.com/xocolatl/periods/compare/v1.0...v1.1
[1.0]: https://github.com/xocolatl/periods/releases/tag/v1.0
