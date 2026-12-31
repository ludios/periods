# Problems found in 7.0.0 in December 2026

A review of everything between upstream 1.2 (b7bc4eac98d5) and 9572dc3bba08. Unless an entry says otherwise, it was reproduced on PostgreSQL 18.7. The full reviews by other models are in `~/.ai-code-reviews/*/b7bc4eac98d583afe474aade534da9478f94d13b..a8b97a84b9abf4be90bd3a94df3c30914a4d36c4`.

Version 8.0.0 removed application time (0fd197d8fa12), and with it the problems of that half. They are listed in this file as of 15512aca4797. 8.0.0 has fixed some more, which its section in `CHANGELOG.md` describes, and which aren't listed here. **8.0.0 still has all the problems below.**

The functions are in `periods--8.0.0.sql`. Until 8.0.0 is deployed, a fix to a function also belongs in `periods--7.0.0--8.0.0.sql`, which has only the functions that differ from 7.0.0; the `upgrade` test fails if the two disagree. After that, neither file may change, and a fix needs a new version, because `ALTER EXTENSION periods UPDATE` does nothing if the version is the same.

The upgrade assumes that a database at 7.0.0 got it from 9fc951566d32 (2026-09-19) or later, which is the deployed state. The script of 7.0.0 changed several times before that without a new version, and the upgrade doesn't account for the earlier states: it fails, or leaves old functions behind.

## Correctness

- **ADD COLUMN on a versioned table succeeds, and the history silently lacks the column** (also in 1.2). The README's procedure avoids it. `add_system_versioning()` already has a query that compares the columns, which `health_checks()` could use too.
- **A REPEATABLE READ transaction whose snapshot is older than `add_system_versioning()`**, but not older than `add_system_time_period()`, writes its changes without history (also in 1.2). If the snapshot is older than both, the write fails.
- **Two versions of a row can be valid at the same time** (also in 1.2). If a transaction starts, then another one deletes a row and commits, and then the first one inserts a row with the same key, the new row starts (at the time of the first transaction) before the old one ends. An UPDATE or DELETE in that situation fails with `invalid row version`, but an INSERT has no old row to compare with.
- **ALTER TABLE ... DISABLE TRIGGER** on a versioned table is allowed, and the changes made after it aren't in the history.
- TRUNCATE of a versioned table truncates its history too. This is upstream's design.

## What was checked and is fine

As of e124efa61ed3, on 18.7 unless an entry says otherwise:

- The regression and isolation tests, also on 18.7 with `--enable-cassert` and on 19.0.
- With `--enable-cassert`: concurrent INSERT ... ON CONFLICT, MERGE, UPDATE, DELETE and savepoints, compared with a separate audit trigger: all expected history rows were there, with the right values, and there were no others. The same without it, while the extension was upgraded from 7.0.0 to 8.0.0.
- Upgrades of populated databases from 1.2 and 7.0.0, the old SQL with the new `periods.so`, and `pg_upgrade` from 17 to 18.
- Restoring dumps of 8.0.0 with event triggers on (also on 19.0), as plain SQL, with `pg_restore`, `pg_restore -1` and `pg_restore -j8`, and dumps of 1.2 and 7.0.0 as the README says.
- Writes to a versioned table take 8 to 28% fewer instructions than in b14b01734cf3, before the history was written without SPI.
