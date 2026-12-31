# Periods and `SYSTEM VERSIONING` for PostgreSQL

[![License](https://img.shields.io/badge/license-PostgreSQL-blue)](https://www.postgresql.org/about/licence/)
[![Code of Conduct](https://img.shields.io/badge/code%20of%20conduct-PostgreSQL-blueviolet)](https://www.postgresql.org/about/policies/coc/)

*requires PostgreSQL 18 or later*

This extension recreates the behavior defined in
[SQL:2016](https://www.iso.org/standard/63556.html) (originally in
SQL:2011) around periods and tables with `SYSTEM VERSIONING`. The idea
is to figure out all the rules that PostgreSQL would like to adopt
(there are some details missing in the standard) and to allow earlier
versions of PostgreSQL to simulate the behavior once the feature is
finally integrated.

# What is a period?

A period is a definition on a table which specifies a name and two
columns. The start column’s value must be strictly inferior to the end
column’s value, and both columns must be non-null. The period’s value
includes the start value but excludes the end value. A period is
therefore very similar to PostgreSQL’s range types.

The standard has two kinds. The `SYSTEM_TIME` period records when a row
was in the table. All other periods are *application time*: they record
when something is true according to the application, such as the dates
between which a price is valid.

This extension only has `SYSTEM_TIME`. For application time, use a range
column and the temporal keys that PostgreSQL has since version 18:

``` sql
CREATE EXTENSION btree_gist; -- for the product_id part of the keys

CREATE TABLE price (
    product_id bigint,
    valid daterange,
    amount numeric,
    PRIMARY KEY (product_id, valid WITHOUT OVERLAPS)
);

CREATE TABLE discount (
    product_id bigint,
    valid daterange,
    percent integer,
    PRIMARY KEY (product_id, valid WITHOUT OVERLAPS),
    FOREIGN KEY (product_id, PERIOD valid) REFERENCES price (product_id, PERIOD valid)
);
```

Such tables can have `SYSTEM VERSIONING` too.

Since extensions cannot modify PostgreSQL’s grammar, we use functions,
views, and triggers to get as close to the standard’s syntax as possible.

# System-versioned tables

## `SYSTEM_TIME`

The type of the period’s columns must be `date`, `timestamp without time
zone`, or `timestamp with time zone`; and they are not modifiable by the
user. In the SQL standard, the start column is `GENERATED ALWAYS AS ROW START`
and the end column is `GENERATED ALWAYS AS ROW END`. This extension uses
triggers to set the start column to `transaction_timestamp()` and the
end column is always `'infinity'`.

***Note:*** It is generally unwise to use anything but `timestamp with
time zone` because changes in the `TimeZone` configuration paramater or
even just Daylight Savings Time changes can distort the history. Even
when only using UTC, we recommend the `timestamp with time zone` type.

``` sql
-- Standard SQL

CREATE TABLE example (
    id bigint PRIMARY KEY,
    value text,
    PERIOD FOR system_time (row_start, row_end)
);
```

``` sql
CREATE TABLE example (
    id bigint PRIMARY KEY,
    value text
);
SELECT periods.add_system_time_period('example', 'row_start', 'row_end');
```

Note that the columns need not exist. They will be created both by the
SQL standard and by this extension.

### Excluding columns

It might be desirable to prevent some columns from updating the
`SYSTEM_TIME` values. For example, perhaps your `users` table has a
column `last_login` which gets updated all the time and you don’t want
to generate a new historical row (see below) for just that. Ideally such
a column would be in its own table, but if not then it can be excluded
with an optional parameter:

``` sql
SELECT periods.add_system_time_period(
            'example',
            excluded_column_names => ARRAY['foo', 'bar']);
```

Excluded columns can be define after the fact, as well.

``` sql
SELECT periods.set_system_time_period_excluded_columns(
            'example',
            ARRAY['foo', 'bar']);
```

This functionality is not present in the SQL standard.

## `WITH SYSTEM VERSIONING`

This special `SYSTEM_TIME` period can be used to keep track of changes
in the table.

``` sql
-- Standard SQL

CREATE TABLE example (
    id bigint PRIMARY KEY,
    value text,
    PERIOD FOR system_time (row_start, row_end)
) WITH SYSTEM VERSIONING;
```

``` sql
CREATE TABLE example (
    id bigint PRIMARY KEY,
    value text
);
SELECT periods.add_system_time_period('example', 'row_start', 'row_end');
SELECT periods.add_system_versioning('example');
```

This instructs the system to keep a record of all changes in the table.
We use a separate history table for this. You can create the history
table yourself and instruct the extension to use it if you want to do
things like choose its storage parameters. If its name isn’t the
table’s name plus `_history`, pass the name as `history_table_name` in
*each* call of `add_system_versioning()` for this table. Otherwise the
extension creates a new, empty history table. It must be a regular table
(not a partitioned one) with the same columns. Its row-level triggers
fire for each row that the extension adds, and run as its owner (unless
their function is `SECURITY DEFINER`). Its rules and its statement-level `INSERT` triggers don’t apply.

## Temporal querying

The SQL standard extends the `FROM` and `JOIN` clauses to allow
specifying a point in time, or even a range of time (shall we say a
*period* of time?) for which we want the data. This only applies to base
tables and so this extension implements them through inlined functions.

``` sql
-- Standard SQL and this extension's equivalent

SELECT * FROM t FOR system_time AS OF '...';
SELECT * FROM t__as_of('...');

SELECT * FROM t FOR system_time FROM '...' TO '...';
SELECT * FROM t__from_to('...', '...');

SELECT * FROM t FOR system_time BETWEEN '...' AND '...';
SELECT * FROM t__between('...', '...');

SELECT * FROM t FOR system_time BETWEEN SYMMETRIC '...' AND '...';
SELECT * FROM t__between_symmetric('...', '...');
```

## Access control

The history table, the view and the helper functions all follow the
ownership and access privileges of the base table. It is not possible to
change the privileges independently. A role that may read only some
columns of the table may read the same columns of the history table and
the view, but can’t use the functions. The history data is also read-only.
In order to trim old data, `SYSTEM VERSIONING` must be suspended.

``` sql
BEGIN;
SELECT periods.drop_system_versioning('t');
GRANT DELETE ON TABLE t_history TO CURRENT_USER;
DELETE FROM t_history WHERE system_time_end < now() - interval '1 year';
SELECT periods.add_system_versioning('t');
COMMIT;
```

The privileges are automatically fixed when system versioning is
resumed.

If the table has row-level security, the history table gets it too. The
policies of the table don’t apply to the history table, though. Until
you create policies on it, only roles that bypass row-level security can
read historical rows. Those are superusers, roles with `BYPASSRLS` and,
unless the table has `FORCE ROW LEVEL SECURITY`, its owner.

``` sql
CREATE POLICY own_rows ON t         USING (owner = current_user);
CREATE POLICY own_rows ON t_history USING (owner = current_user);
```

The view and the functions that query the past apply both to the role
that uses them. That role needs the `SELECT` privilege on the table,
even if it uses them through a view that belongs to another role.

If you turn row-level security off for the table, it stays on for the
history table, and keeps hiding historical rows without an error. If
nobody needs that anymore, also run
`ALTER TABLE t_history DISABLE ROW LEVEL SECURITY`.

## Altering a table with system versioning

The SQL Standard does not say much about what should happen to a table
with system versioning when the table is altered. While system
versioning is active, this extension rejects a command that

  - drops an object which it needs,
  - makes the columns of the table differ from those of its history table
    in name, type, type modifier (such as the length of a `varchar`) or
    collation. Their defaults and `NOT NULL` constraints may differ.
  - disables or replaces one of the three triggers that it created on the
    table. `ENABLE REPLICA TRIGGER` counts as disabling, because the
    trigger then doesn’t fire in normal sessions.

The way to make such changes is:

``` sql
BEGIN;
SELECT periods.drop_system_versioning('t');
ALTER TABLE t ...;
ALTER TABLE t_history ...;
SELECT periods.add_system_versioning('t');
COMMIT;
```

Do all of it in one transaction. Otherwise, the history lacks what other
sessions change between two steps.

It is up to you to make sure you alter the history table in a way that
is compatible with the main table. Re-activating system versioning will
verify this.

`drop_system_versioning()` drops the view and the functions that query
the past. If other objects depend on them, such as your own views, it
fails unless you pass `'CASCADE'` as its second argument. That drops
those objects too, and you have to create them again.

The triggers, constraints and columns that the `SYSTEM_TIME` period
needs stay protected after `drop_system_versioning()`. To drop one of
them, also call `drop_system_time_period()`. Before you drop or rename an
excluded column, call `set_system_time_period_excluded_columns()` with a
list that doesn’t contain it.

## Restoring a dump

Restore a dump into an empty database, as a superuser. A dump of a
database with version 8.0.0 doesn’t need anything special, unless you
use the option `--enable-row-security`. In that case, turn event
triggers off, as shown below.

The extension recognizes a restore by the settings `check_function_bodies`
and `row_security`, which `pg_dump` and `pg_restore` both turn off. As
long as both are off in a session, changes to the owner, the privileges
and the row-level security of a table don’t reach its history objects,
and `GRANT` on these isn’t checked. The next DDL command in any other
session corrects that. The extension also doesn’t check then whether a
command changes the columns or disables the triggers of a table with
system versioning, and nothing corrects or reports that later. So don’t
make such changes in a session that has just run a dump, or in a script
that begins with those settings.

A dump of a database with an older version contains tables which version
8.0.0 doesn’t have. First create the extension in the empty database
with the version that the dumped database had, for example with
`CREATE EXTENSION periods VERSION '7.0.0'`. Then restore the dump with
event triggers turned off:

``` sh
PGOPTIONS='-c event_triggers=off' pg_restore --exit-on-error -d DATABASE FILE
PGOPTIONS='-c event_triggers=off' psql -X -v ON_ERROR_STOP=1 -d DATABASE -f FILE
```

Otherwise, the event triggers of the older version reject `GRANT` and
`REVOKE` statements, for all objects in the database.

***Don’t use the `--jobs` (`-j`) option of `pg_restore` with such a
dump.*** It can load the tables of the older version in the wrong order,
which fails and loses their rows. If you use the restored database
despite that error, the affected tables silently don’t keep their
history.

Afterwards, upgrade.

## Upgrading from 7.0.0

``` sql
ALTER EXTENSION periods UPDATE;
```

If the database has a version older than 7.0.0, first run
`ALTER EXTENSION periods UPDATE TO '7.0.0'`.

The upgrade itself takes a fraction of a second. But it first waits for
each open transaction that has written to a table with a period, and
meanwhile, other writes to such tables wait for the upgrade. To give up
instead of blocking them for long, set `lock_timeout`, and try again if
it fails.

If a table with system versioning has row-level security, the upgrade
turns that on for its history table, and warns about it. From then on,
only roles that bypass row-level security can read historical rows,
until you create policies on the history table, as described above.

Version 7.0.0 allowed you to change the columns of a table with system
versioning without those of its history table, and to disable the
triggers that write its history. The upgrade warns about each such
table. Its history may be incomplete, or `UPDATE` and `DELETE` may fail.
From then on, a command such as `ALTER TABLE` or `COMMENT` fails for that
table or its history table, unless it corrects everything that the
upgrade warned about. To correct that, suspend system versioning as
described above, and before you resume it:

  - Make the columns of the history table the same as those of the table.
    If a column of the table was renamed, rename it in the history table
    too. A new column there wouldn’t contain the old values.
  - Enable the triggers. If one doesn’t exist, call
    `drop_system_time_period()`, and then `add_system_time_period()` with
    the arguments that you originally used.

This doesn’t bring back what the history lacks: the changes that were
made without the triggers, and the old values of a column that only the
table had.

Version 8.0.0 removed application time. The upgrade fails, and changes
nothing, if the database still has an application-time period, a unique
key or foreign key made by this extension, a `FOR PORTION OF` view, or a
view that calls one of the removed predicate functions. PostgreSQL
doesn’t track calls inside function bodies written as strings, so search
your own functions and application for calls to `periods.contains()`,
`periods.overlaps()` and the like.

# Contributions

***Contributions are very much welcome\!***

If you would like to help implement the missing features, optimize them,
or rewrite them in C, please don’t hesitate to do so.

This project adheres to the [PostgreSQL Community Code of
Conduct](https://www.postgresql.org/about/policies/coc/).

Released under the [PostgreSQL
License](https://www.postgresql.org/about/licence/).

# Acknowledgements

The project would like extend special thanks to:

  - [Christoph Berg](https://github.com/df7cb/) for Debian packaging,
  - [Devrim Gündüz](https://github.com/devrimgunduz) for RPM packaging,
    and
  - [Mikhail Titov](https://github.com/mlt) for Appveyor and Windows
    support.

