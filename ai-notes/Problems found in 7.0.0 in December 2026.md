# Problems found in 7.0.0 in December 2026

A review of everything between upstream 1.2 (b7bc4eac98d5) and 9572dc3bba08. Unless an entry says otherwise, it was reproduced on PostgreSQL 18.7. The full reviews by other models are in `~/.ai-code-reviews/*/b7bc4eac98d583afe474aade534da9478f94d13b..a8b97a84b9abf4be90bd3a94df3c30914a4d36c4`.

Version 8.0.0 removed application time (0fd197d8fa12), and with it the problems of that half. They are listed in this file as of 15512aca4797. **8.0.0 still has all the problems below.**

The functions are in `periods--8.0.0.sql`. Until 8.0.0 is deployed, a fix to a function also belongs in `periods--7.0.0--8.0.0.sql`, which has only the functions that differ from 7.0.0; the `upgrade` test fails if the two disagree. After that, neither file may change, and a fix needs a new version, because `ALTER EXTENSION periods UPDATE` does nothing if the version is the same.

The upgrade assumes that a database at 7.0.0 got it from 9fc951566d32 (2026-09-19) or later, which is the deployed state. The script of 7.0.0 changed several times before that without a new version, and the upgrade doesn't account for the earlier states: it fails, or leaves old functions behind.

## Security

- **Superuser through the history table** (also in 1.2). `write_history()` and `truncate_system_versioning()` are SECURITY DEFINER, and run the history table's triggers, rules, CHECK constraints and index expressions as the extension's owner. The table's owner can add those. So any role that can create a table can become superuser. The owner has only SELECT on the history table, so switching to the owner around the INSERT isn't enough: it needs an insert without an ACL check, such as `ExecSimpleRelationInsert()`, which would also replace the plan cache but ignores rules and statement triggers. The TRUNCATE needs the same care.
- **Superuser through a role name** (also in 1.2). The GRANT and REVOKE propagation in `health_checks()` pastes `a.rolname` without `quote_ident()`. A role with CREATEROLE can exploit it. For the same reason, `GRANT SELECT ON t TO "app-user"` fails on a versioned table.
- **The ownership check of 7.0.0 can be bypassed**, because `_outer_user()` returns the role of the session, and PostgreSQL runs some code of other roles without a SECURITY DEFINER function being involved. Such code can call `periods.drop_system_versioning()` on any table of the session's role:
    - an index expression, while ANALYZE, REINDEX or autovacuum evaluates it (then the session's role is a superuser). Raising an error in `outer_user()` if `InSecurityRestrictedOperation()` fixed this in a trial.
    - a trigger on a table with a foreign key ON DELETE CASCADE to a table of somebody else, when they delete a row. That isn't a security-restricted operation, so the trial fix doesn't help.
- **Row-level security doesn't apply to the history.** If a policy shows a role only one row of the base table, that role can still read all rows, old and current, through `t_with_history`, and all old rows in `t_history`. The view runs with the privileges of its owner, and the history table doesn't get the policies of the base table.

## Correctness

- **Restoring a dump loses privileges** (also in 1.2), unless event triggers are off. `health_checks()` rejects the GRANT and REVOKE statements, for all objects in the database, while the history objects still have their default privileges. The README has the procedure.
- **`pg_restore -j` can lose the rows of `periods.system_time_periods` and `periods.system_versioning`** (also in 1.2). Both have a foreign key to `periods.periods`, and a parallel restore can load them first. After that, versioned tables silently don't keep their history. It failed in 2 of 3 runs with `-j8`. Dropping these foreign keys would fix it.
- **DDL waits for unrelated DDL** (also in 1.2). `rename_following()` calls `pg_get_constraintdef()` for every period after every DDL command, which locks every table that has a period (ACCESS SHARE). While a transaction which altered one of them is open, even CREATE TEMP TABLE in another session waits, and two such transactions deadlock. 0af8dd5f2890 looked only at periods whose recorded column had gone missing; bdd213f0b10f reverted that together with the rest.
- **ADD COLUMN on a versioned table succeeds, and the history silently lacks the column** (also in 1.2). The README's procedure avoids it. `add_system_versioning()` already has a query that compares the columns, which `health_checks()` could use too.
- **Virtual generated columns** (the default kind in PostgreSQL 18) are NULL in the history. STORED ones are right.
- **A REVOKE anywhere in the database can fail** (also in 1.2) after a GRANT SELECT on a versioned table to a superuser, or to a role that already has the privilege through another role or PUBLIC. The propagation asks `has_table_privilege()`, but the later check wants an explicit ACL entry. For the same reason, a GRANT SELECT on one versioned table can fail because of another one: if a role has SELECT on table b both directly and through a role, and then loses the membership, the next GRANT on table a tries to grant the history objects of both tables to the grantees of both.
- **`excluded_column_names`** (also in 1.2): an UPDATE of only excluded columns fails with `cannot insert or update column "system_time_start"` if TOAST moves another column out of line, or if a stored generated column depends on the excluded one. Comparing with `datum_image_eq()` and skipping columns with `attgenerated` fixed both in a trial.
- **A REPEATABLE READ transaction whose snapshot is older than `add_system_versioning()`**, but not older than `add_system_time_period()`, writes its changes without history (also in 1.2). If the snapshot is older than both, the write fails.
- **Two versions of a row can be valid at the same time** (also in 1.2). If a transaction starts, then another one deletes a row and commits, and then the first one inserts a row with the same key, the new row starts (at the time of the first transaction) before the old one ends. An UPDATE or DELETE in that situation fails with `invalid row version`, but an INSERT has no old row to compare with.
- **One missing constraint blocks every DROP** (the bounds check since 7.0.0, the infinity check also in 1.2). `drop_protection()` raises an error on every DROP in the database if a constraint named in the extension's catalog is missing. That happens after an upgrade from a 1.2 database where somebody had dropped a bounds check, and after renaming the infinity check of a `date` or `timestamp` period, which `rename_following()` can't follow. The upgrade to 8.0.0 has DROP statements, so it fails too in such a database, and changes nothing.
- **Existing columns with a NOT NULL constraint that is NOT VALID** (new in PostgreSQL 18) are accepted by `add_system_time_period()` even if they contain NULL. An UPDATE or DELETE of such a row then fails with `unexpected NULL in period start column`. The function looks only at `attnotnull`.
- **The start or end column can be dropped** if the same ALTER TABLE adds a constraint with the name of the bounds check. After that, every INSERT fails with `unexpected type: 0`.
- **A table can become the history table and get a period of its own** if `add_system_versioning()` and `add_system_time_period()` run at the same time in two sessions. Its rows then end at infinity.
- **ALTER TABLE ... DISABLE TRIGGER** on a versioned table is allowed, and the changes made after it aren't in the history.
- TRUNCATE of a versioned table truncates its history too. This is upstream's design.

## What was checked and is fine

- The regression suite passes on 18.7, 18.7 with `--enable-cassert`, and 19.0.
- Random concurrent INSERT ... ON CONFLICT, MERGE, UPDATE, DELETE and savepoints, compared with a separate audit trigger: all 136,428 expected history rows were there, with the right values, and there were no others. The same while the extension was upgraded from 7.0.0 to 8.0.0.
- Upgrades of populated databases from 1.2 and 7.0.0, the old SQL with the new `periods.so`, `pg_upgrade` from 17 to 18, and restoring dumps with event triggers off.
