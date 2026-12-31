# A transaction that doesn't see the last change of a table's period or SYSTEM
# VERSIONING, because its snapshot is older, must not make another one.  If it
# changes rows of the table, it must write history all the same.

setup
{
    SET client_min_messages TO warning;
    CREATE EXTENSION IF NOT EXISTS periods;
    CREATE TABLE a (id integer PRIMARY KEY);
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
    DROP TABLE IF EXISTS a, a_history;
    DROP EXTENSION periods;
}

session s1
setup               { BEGIN ISOLATION LEVEL REPEATABLE READ; }
step s1_snapshot    { SELECT count(*) FROM periods.system_versioning; }
step s1_drop        { SELECT periods.drop_system_time_period('a'); }
step s1_version     { SELECT periods.add_system_versioning('a'); }
step s1_update      { UPDATE a SET id = 2; }
step s1_commit      { COMMIT; }

session s2
setup               { SET client_min_messages TO warning; }
step s2_version     { SELECT periods.add_system_versioning('a'); }
step s2_drop        { SELECT periods.drop_system_time_period('a'); }

session s3
step s3_check
{
    SELECT table_name FROM periods.periods;
    SELECT table_name FROM periods.system_time_periods;
    SELECT table_name FROM periods.system_versioning;
}

step s3_history     { SELECT id FROM a_history; }

permutation s1_snapshot s2_version s1_drop    s1_commit s3_check
permutation s1_snapshot s2_drop    s1_version s1_commit s3_check
permutation s1_snapshot s2_version s1_update  s1_commit s3_history
