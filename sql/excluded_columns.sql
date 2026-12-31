/* Leave out CONTEXT, which has line numbers of our functions */
\set SHOW_CONTEXT never

/* Run tests as unprivileged user */
SET ROLE TO periods_unprivileged_user;

CREATE TABLE excl (
    value text NOT NULL,
    null_value integer,
    flap text NOT NULL
);
SELECT periods.add_system_time_period('excl', excluded_column_names => ARRAY['xmin']); -- fails
SELECT periods.add_system_time_period('excl', excluded_column_names => ARRAY['none']); -- fails
SELECT periods.add_system_time_period('excl', excluded_column_names => ARRAY['flap']); -- passes
SELECT periods.add_system_versioning('excl');

TABLE periods.periods;
TABLE periods.system_time_periods;
TABLE periods.system_versioning;

BEGIN;
SELECT CURRENT_TIMESTAMP AS now \gset
INSERT INTO excl (value, flap) VALUES ('hello world', 'off');
COMMIT;
SELECT value, null_value, flap, system_time_start <> :'now' AS changed FROM excl;

UPDATE excl SET flap = 'off';
UPDATE excl SET flap = 'on';
UPDATE excl SET flap = 'off';
UPDATE excl SET flap = 'on';
SELECT value, null_value, flap, system_time_start <> :'now' AS changed FROM excl;

BEGIN;
SELECT CURRENT_TIMESTAMP AS now2 \gset
UPDATE excl SET value = 'howdy folks!';
COMMIT;
SELECT value, null_value, flap, system_time_start <> :'now' AS changed FROM excl;

UPDATE excl SET null_value = 0;
SELECT value, null_value, flap, system_time_start <> :'now2' AS changed FROM excl;

/* Test directly setting the excluded columns */
SELECT periods.drop_system_versioning('excl');
ALTER TABLE excl ADD COLUMN flop text;
ALTER TABLE excl_history ADD COLUMN flop text;
SELECT periods.add_system_versioning('excl');

SELECT periods.set_system_time_period_excluded_columns('excl', ARRAY['flap', 'flop']);
TABLE periods.system_time_periods;
UPDATE excl SET flop = 'flop';
SELECT value, null_value, flap, flop FROM excl;
SELECT value, null_value, flap, flop FROM excl_history ORDER BY system_time_start;

SELECT periods.drop_system_versioning('excl', drop_behavior => 'CASCADE', purge => true);
DROP TABLE excl;

/* An excluded column can feed a generated one, or be so large that another column moves out of line */
CREATE TABLE excl_storage (
    value text,
    flap text,
    doubled text GENERATED ALWAYS AS (flap || flap) STORED
);
ALTER TABLE excl_storage ALTER value SET STORAGE EXTERNAL, ALTER flap SET STORAGE MAIN;
SELECT periods.add_system_time_period('excl_storage', excluded_column_names => ARRAY['flap']);
SELECT periods.add_system_versioning('excl_storage');
INSERT INTO excl_storage (value, flap) VALUES (repeat('v', 1500), 'off');
UPDATE excl_storage SET flap = 'on';
SELECT left(value, 3), flap, doubled FROM excl_storage_with_history;
UPDATE excl_storage SET flap = (SELECT string_agg(md5(i::text), '') FROM generate_series(1, 50) AS i);
SELECT left(value, 3), left(flap, 3), pg_column_toast_chunk_id(value) IS NOT NULL AS out_of_line FROM excl_storage;
SELECT count(*) FROM excl_storage_history;
UPDATE excl_storage SET value = 'v';
SELECT left(value, 3), left(flap, 3) FROM excl_storage_history;
SELECT periods.drop_system_versioning('excl_storage', drop_behavior => 'CASCADE', purge => true);
DROP TABLE excl_storage;
