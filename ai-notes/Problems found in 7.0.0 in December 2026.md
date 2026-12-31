# Problems found in 7.0.0 in December 2026

A review of everything between upstream 1.2 (b7bc4eac98d5) and a8b97a84b9ab. Nothing here is fixed yet. Unless an entry says otherwise, it was reproduced on PostgreSQL 18.7. The full reviews by other models are in `~/.ai-code-reviews/*/b7bc4eac98d583afe474aade534da9478f94d13b..a8b97a84b9abf4be90bd3a94df3c30914a4d36c4`.

SQL fixes need a new version (`periods--7.0.0--7.0.1.sql`, plus `DATA` and `default_version`), because `ALTER EXTENSION periods UPDATE` never runs the 1.2--7.0.0 script again on a database which is already at 7.0.0. That script changed after 2026-08-30 without a new version number, so two databases at "7.0.0" can have different function bodies. This gives a9632ece8aebd2ccaddf1dd74e35b401 if the functions are those of 9fc951566d32 or later:

```sql
SELECT md5(string_agg(p.oid::regprocedure::text || md5(p.prosrc) || p.prosecdef || coalesce(p.proconfig::text, ''), '|' ORDER BY p.oid::regprocedure::text COLLATE "C")) FROM pg_proc AS p WHERE p.pronamespace = 'periods'::regnamespace AND p.prosrc !~ '^[a-z_]+$';
```

## System versioning, event triggers and security

- **Superuser through the history table** (also in 1.2). `write_history()` is SECURITY DEFINER, and its INSERT evaluates CHECK constraints and index expressions of the history table as the extension's owner. The table's owner can add those. So any role that can create a table can become superuser. The owner has only SELECT on the history table, so switching to the owner around the SPI INSERT isn't enough: it needs an insert without an ACL check, such as `ExecSimpleRelationInsert()`, which would also replace the plan cache.
- **Superuser through a role name** (also in 1.2). The GRANT and REVOKE propagation in `health_checks()` pastes `a.rolname` without `quote_ident()`. A role with CREATEROLE can exploit it. For the same reason, `GRANT SELECT ON t TO "app-user"` fails on a versioned table.
- **The ownership check of 7.0.0 can be bypassed.** `_outer_user()` returns the superuser while ANALYZE, REINDEX or autovacuum evaluates an index expression as the table's owner, so that expression can call `periods.drop_system_versioning()` on anyone's table. Raising an error in `outer_user()` if `InSecurityRestrictedOperation()` fixed this in a trial.
- **Restoring a dump loses GRANTs, and triggers and constraints if there is a temporal foreign key** (also in 1.2). See "Restoring a dump of a database with periods.md".
- **DDL waits for unrelated DDL** (also in 1.2). `rename_following()` calls `pg_get_constraintdef()` for every period after every DDL command, which locks every table that has a period (ACCESS SHARE). While a transaction which altered one of them is open, even CREATE TEMP TABLE in another session waits, and two such transactions deadlock. 0af8dd5f2890 looked only at periods whose recorded column had gone missing; bdd213f0b10f reverted that together with the rest.
- **ADD COLUMN on a versioned table succeeds, and the history silently lacks the column** (also in 1.2). The README's procedure avoids it. `health_checks()` could compare the columns and raise an error.
- **Virtual generated columns** (the default kind in PostgreSQL 18) are NULL in the history. STORED ones are right.
- **A REVOKE anywhere in the database can fail** (also in 1.2) after a GRANT SELECT on a versioned table to a superuser, or to a role that already has the privilege through another role or PUBLIC. The propagation asks `has_table_privilege()`, but the later check wants an explicit ACL entry.
- **GRANT of more than SELECT fails** (also in 1.2) on a table that has both versioning and a portion view, because the propagation grants every privilege on every object. Grouping by `object_name` and `privilege_type` too fixed this in a trial.
- **`excluded_column_names`** (also in 1.2): an UPDATE of only excluded columns fails with `cannot insert or update column "system_time_start"` if TOAST moves another column out of line, or if a stored generated column depends on the excluded one. Comparing with `datum_image_eq()` and skipping columns with `attgenerated` fixed both in a trial.
- **A REPEATABLE READ transaction whose snapshot is older than `add_system_versioning()`** writes its changes without history (also in 1.2).
- **One missing constraint blocks every DROP.** `drop_protection()` raises an error on every DROP in the database if a constraint named in the extension's catalog is missing. That happens after an upgrade from a 1.2 database where somebody had dropped a bounds check, and after renaming a constraint which `rename_following()` can't follow: the bounds check of a period over a domain, the infinity check of a `date` or `timestamp` period, or a PRIMARY KEY that backs a unique key.
- TRUNCATE of a versioned table truncates its history too. This is upstream's design.

## Application-time periods

Regressions from 1.2:

- `update_portion_of()` gives the slices the DEFAULT of a primary key column instead of the row's value. With `PRIMARY KEY (tenant, s, e)` and `tenant int DEFAULT 1`, the slices of tenant 7 go to tenant 1. 1.2 raised an error. The same rule gives the slices new ids with `PRIMARY KEY (id, s, e)` and a serial `id`, which the test `fp_dpk` expects.
- `update_portion_of()` finds the row by primary key only, so while a deferrable primary key has duplicates, it updates several rows.
- DELETE on a referenced table now needs the UPDATE privilege too, because the check uses FOR KEY SHARE.
- `add_unique_key()` fails for types whose `=` is outside `pg_catalog`, such as `ltree`, because of the pinned `search_path`.

Also in 1.2:

- `update_portion_of()` inserts the slices even if its UPDATE matched zero rows. After a concurrent DELETE or a concurrent portion update, this silently resurrects or duplicates periods. The fix is to check the row count.
- `update_portion_of()` loses changes that JSON can't express: `'"1"'` to `'1'` in a jsonb column, a jsonb null, and array lower bounds. A column added after the view was created gets its DEFAULT in the slices. `SET CONSTRAINTS ALL DEFERRED` stays in effect for the rest of the transaction.
- Temporal foreign keys can leave orphans under REPEATABLE READ (not under READ COMMITTED or SERIALIZABLE), and when row-level security hides the child rows from the role that deletes the parent. The checks run with the privileges of whoever runs the statement.
- `add_foreign_key()` rejects existing rows whose key is NULL, although new ones are accepted.
- DROP TABLE ... CASCADE and DROP SCHEMA ... CASCADE fail if a table has a portion view.
- `add_for_portion_view()` without arguments is a syntax error.

About 1,700 of the 3,700 lines of SQL functions exist only for application-time periods, unique and foreign keys, and FOR PORTION OF. If nobody uses them, deleting them removes this whole section. PostgreSQL 18 has WITHOUT OVERLAPS and temporal foreign keys itself.

## What was checked and is fine

- The regression suite passes on 17.12, 18.7, and 18.7 with `--enable-cassert`.
- Random concurrent INSERT ... ON CONFLICT, MERGE, UPDATE, DELETE and savepoints, compared with a separate audit trigger: all 136,428 expected history rows were there, with the right values, and there were no others.
- ALTER EXTENSION UPDATE of a populated 1.2 database, 1.2's SQL with the new `periods.so`, and `pg_upgrade` from 17 to 18.
