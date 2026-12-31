# DML hot-path benchmark suite

An A/B benchmark comparing the per-row DML cost of two builds of the
`periods` extension — typically `origin/master` (1.2) as side A and a work
branch as side B.  Only DML paths are measured (INSERT/UPDATE/DELETE
on tables the extension instruments); one-time DDL such as
`add_system_time_period()` is deliberately out of scope.

## Scenarios

| scenario            | rows/txn | what it measures |
|---------------------|----------|------------------|
| `plain_insert`      | 1        | control: table with no periods machinery.  A/B must be ~equal or the harness is unfair. |
| `plain_update`      | 1        | control, update path. |
| `v_insert_single`   | 1        | SYSTEM_TIME + versioning: `generated_always_as_row_start_end()` + `write_history()` per row.  Isolates the §3.2 `search_path` pin on the two C triggers (no history INSERT happens on this path). |
| `v_insert_batch1k`  | 1000     | same, amplified; per-row µs = txn latency in ms. |
| `v_update_single`   | 1        | update on a versioned table: pin + `OnlyExcludedColumnsChanged()` + writing a history row.  1.2 planned an `INSERT` for each row and leaked the plan, 7.0.0 cached the plan, and 8.0.0 inserts without one (`InsertIntoHistory()`), so expect each to be faster than the one before. |
| `v_update_batch1k`  | 1000     | same, amplified, rolled back. |
| `v_delete_batch1k`  | 1000     | delete on a versioned table: pin + history INSERT; no `OnlyExcludedColumnsChanged()`. |
| `v_update_excl`     | 1        | update touching only an excluded column: `write_history()` returns right after `OnlyExcludedColumnsChanged()`, isolating that query's added join (sol T2) + the pin, with no history INSERT confound. |

All state-changing transactions either roll back or touch bounded state, and
the driver runs `VACUUM ANALYZE` between iterations, so both sides see the
same bloat trajectory.

## Requirements

Two PostgreSQL installs (same server version, ideally the same non-cassert
build copied twice) with the two extension builds installed via
`make PG_CONFIG=<install>/bin/pg_config install`, and one running cluster per
install, both listening on the same unix socket directory with different
ports.  Versions before 8.0.0 also need `btree_gist` in their install.
Benchmark-friendly settings for both clusters:

    fsync = off
    synchronous_commit = off
    full_page_writes = off
    autovacuum = off
    jit = off
    shared_buffers = 512MB
    max_wal_size = 8GB
    checkpoint_timeout = 60min

## Running

    A_BIN=.../pgA/bin  A_PORT=6431  A_LABEL=master \
    B_BIN=.../pgB/bin  B_PORT=6432  B_LABEL=prime  \
    PGHOST=/tmp/pb ITERS=5 \
    ./run.sh /path/to/output-dir

The driver recreates the `bench` database on both sides, runs every scenario
`ITERS` times per side in alternating A/B order (to cancel machine drift),
writes `results.csv`, and prints a median-latency summary via
`summarize.py`.  `TXN_SCALE=5` (percent) gives a quick smoke run.

## Interpreting

- Δ% is the change in median latency of side B relative to side A; positive
  means B is slower.
- `v_update_*`/`v_delete_*` mix several effects.  Compared with 1.2, 7.0.0 has
  the §3.2 pin (regression), the sol T2 join (regression), and the §4.1
  plan-cache fix (improvement), and 8.0.0 also inserts history rows without an
  `INSERT` statement (improvement).  Use `v_insert_*` for the pin alone and
  `v_update_excl` for pin + T2 join.
