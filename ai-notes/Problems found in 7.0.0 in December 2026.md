# Problems found in 7.0.0 in December 2026

A review of everything between upstream 1.2 (b7bc4eac98d5) and 9572dc3bba08. Unless an entry says otherwise, it was reproduced on PostgreSQL 18.7. The full reviews by other models are in `~/.ai-code-reviews/*/b7bc4eac98d583afe474aade534da9478f94d13b..a8b97a84b9abf4be90bd3a94df3c30914a4d36c4`.

Version 8.0.0 removed application time (0fd197d8fa12), and with it the problems of that half. They are listed in this file as of 15512aca4797. 8.0.0 has fixed some more, which its section in `CHANGELOG.md` describes, and which aren't listed here. **8.0.0 still has all the problems below.**

The functions are in `periods--8.0.0.sql`. Until 8.0.0 is deployed, a fix to a function also belongs in `periods--7.0.0--8.0.0.sql`, which has only the functions that differ from 7.0.0; the `upgrade` test fails if the two disagree. After that, neither file may change, and a fix needs a new version, because `ALTER EXTENSION periods UPDATE` does nothing if the version is the same.

The upgrade assumes that a database at 7.0.0 got it from 9fc951566d32 (2026-09-19) or later, which is the deployed state. The script of 7.0.0 changed several times before that without a new version, and the upgrade doesn't account for the earlier states: it fails, or leaves old functions behind.

## Correctness

- **Two versions of a row can be valid at the same time** (also in 1.2). If a transaction starts, then another one deletes a row and commits, and then the first one inserts a row with the same key, the new row starts (at the time of the first transaction) before the old one ends. An UPDATE or DELETE in that situation fails with `invalid row version`, but an INSERT has no old row to compare with.
- **The check of the columns and triggers of a versioned table has gaps.** `SELECT periods._versioning_problems(ARRAY(SELECT table_name FROM periods.system_versioning))` lists all tables that have such a problem, however they got it. The check doesn't run while event triggers are off, or while `check_function_bodies` and `row_security` are both off, as in a restore. In a REPEATABLE READ or SERIALIZABLE transaction it uses the snapshot of the transaction, so `ALTER TABLE` can miss that another session called `add_system_versioning()` meanwhile, and `add_system_versioning()` can miss that another session disabled a trigger meanwhile. It also doesn't notice `ALTER TYPE ... CASCADE` if a *parent* of the versioned table was created with `OF type`.
- TRUNCATE of a versioned table truncates its history too. This is upstream's design.

## What was checked and is fine

As of 131d44b2600d, on 18.7 unless an entry says otherwise. After that, `periods.c` didn't change up to ce157c6f4ef6, but the SQL did, so everything except the comparison with `--enable-cassert`, the old SQL with the new `periods.so`, and `pg_upgrade` from 17 to 18 was repeated at ce157c6f4ef6:

- The regression and isolation tests, also on 18.7 with `--enable-cassert` and on 19.0.
- With `--enable-cassert`: concurrent INSERT ... ON CONFLICT, MERGE, UPDATE, DELETE and savepoints, compared with a separate audit trigger: all expected history rows were there, with the right values, and there were no others. The same without it, while the extension was upgraded from 7.0.0 to 8.0.0.
- Upgrades of populated databases from 1.2 and 7.0.0, the old SQL with the new `periods.so`, `pg_upgrade` from 17 to 18 with 7.0.0, and from 18 to 19 with 8.0.0.
- Restoring dumps of 8.0.0 with event triggers on (also on 19.0), as plain SQL, with `pg_restore`, `pg_restore -1` and `pg_restore -j8`, and dumps of 1.2 and 7.0.0 as the README says.
- Writes to a versioned table took 8 to 28% fewer instructions in 8cb8ed2170c9 than in b14b01734cf3, before the history was written without SPI.

## Decisions about 8.0.0 that reviewers will question

- `health_checks()` recognizes a restore by two settings that any role can change, and then neither checks nor repairs the privileges of history objects. Repairing them during `pg_restore --jobs` doesn't work: several sessions grant privileges on the history objects of the same table at once, and a concurrent repair fails or removes what the dump granted. Whoever abuses this has to own the table, and could remove its SYSTEM VERSIONING anyway. The next DDL command in a normal session repairs everything. The README describes it.
- Statement-level `INSERT` triggers and rules on a history table don't run, because `InsertIntoHistory()` doesn't use an `INSERT` statement. The owner of the table has only `SELECT` on it, and nobody else may run the owner's functions.
- `health_checks()` looks for differing columns and disabled triggers only on tables that the command is about, their descendants, and tables of a composite type that it is about. A database from 7.0.0 can have tables with such problems, and unrelated DDL must keep working there. The price is that harmless commands about such a table, such as `COMMENT`, fail too, and so do commands about its parent.
- `_versioning_problems()` compares the text of `pg_get_triggerdef()`, because that covers the events, `WHEN`, `UPDATE OF`, the function and its arguments at once. A future PostgreSQL version could format that text differently; the `system_versioning` test would then fail at `add_system_versioning()`.
- Each DDL command compares the history objects of all versioned tables with their tables, instead of only those that it names. This also finds changes that event triggers don't report, such as `DROP OWNED`. With 200 versioned tables, a `CREATE TEMP TABLE` takes about 30 ms.
