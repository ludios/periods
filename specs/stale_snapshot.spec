# A transaction that doesn't see the last change of a table's period or SYSTEM
# VERSIONING, because its snapshot is older, must not make another one.  If it
# changes rows of the table, it must write history all the same.

setup
{
    SET client_min_messages TO warning;
    CREATE EXTENSION IF NOT EXISTS periods;
    CREATE ROLE periods_former_owner;
    CREATE TABLE a (id integer PRIMARY KEY);
    ALTER TABLE a OWNER TO periods_former_owner;
    CREATE TABLE a_history (id integer, system_time_start timestamptz NOT NULL, system_time_end timestamptz NOT NULL);
    CREATE TABLE b (id integer PRIMARY KEY);
}
setup
{
    SELECT FROM periods.add_system_time_period('a');
}
setup
{
    INSERT INTO a VALUES (1);
}

teardown
{
    SET client_min_messages TO warning;
    DO $$
    BEGIN
        PERFORM periods.drop_system_versioning('a', purge => true);
    END;
    $$;
    DROP TABLE IF EXISTS a, a_history, b;
    DROP ROLE periods_former_owner;
    DROP EXTENSION periods;
}

session s1
setup               { BEGIN ISOLATION LEVEL REPEATABLE READ; }
step s1_snapshot    { SELECT count(*) FROM periods.system_versioning; }
step s1_drop        { SELECT periods.drop_system_time_period('a'); }
step s1_drop_role   { SET LOCAL ROLE periods_former_owner; SELECT periods.drop_system_time_period('a'); }
step s1_version     { SELECT periods.add_system_versioning('a'); }
step s1_period_b    { SELECT periods.add_system_time_period('b'); }
step s1_period_h    { SELECT periods.add_system_time_period('a_history'); }
step s1_update      { UPDATE a SET id = 2; }
step s1_commit      { COMMIT; }

session s2
setup               { SET client_min_messages TO warning; }
step s2_drop        { SELECT periods.drop_system_time_period('a'); }
step s2_owner       { ALTER TABLE a OWNER TO CURRENT_USER; }
step s2_version     { SELECT periods.add_system_versioning('a'); }
step s2_period_b    { SELECT periods.add_system_time_period('b'); }
step s2_period_h    { SELECT periods.add_system_time_period('a_history'); }

session s3
step s3_check
{
    SELECT table_name FROM periods.periods ORDER BY table_name::text;
    SELECT table_name FROM periods.system_time_periods ORDER BY table_name::text;
    SELECT table_name FROM periods.system_versioning;
}
step s3_history     { SELECT id FROM a_history; }

permutation s1_snapshot s2_version  s1_drop      s1_commit s3_check
permutation s1_snapshot s2_drop     s1_version   s1_commit s3_check

# The transaction doesn't see that b has a period, or that a_history is a
# history table, or that it has a period
permutation s1_snapshot s2_period_b s1_period_b  s1_commit s3_check
permutation s1_snapshot s2_version  s1_period_h  s1_commit s3_check
permutation s1_snapshot s2_period_h s1_version   s1_commit s3_check

permutation s1_snapshot s2_owner    s1_drop_role s1_commit s3_check
permutation s1_snapshot s2_version  s1_update    s1_commit s3_history
