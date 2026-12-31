# A table can't become a history table and get a period at the same time

setup
{
    SET client_min_messages TO warning;
    CREATE EXTENSION IF NOT EXISTS periods;
    CREATE TABLE a (id integer PRIMARY KEY);
    CREATE TABLE a_history (id integer, system_time_start timestamptz NOT NULL, system_time_end timestamptz NOT NULL);
}
setup { SELECT FROM periods.add_system_time_period('a'); }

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
setup               { BEGIN; }
step s1_version     { SELECT periods.add_system_versioning('a'); }
step s1_commit      { COMMIT; }

session s2
setup               { BEGIN; }
step s2_period      { SELECT periods.add_system_time_period('a_history'); }
step s2_commit      { COMMIT; }

permutation s1_version s2_period s1_commit s2_commit
permutation s2_period s1_version s2_commit s1_commit
