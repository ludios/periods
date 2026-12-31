-- 1000-row update on the versioned table, rolled back.  Each row writes a
-- history row.
BEGIN;
UPDATE bench.versioned SET value = value + 1 WHERE id <= 1000;
ROLLBACK;
