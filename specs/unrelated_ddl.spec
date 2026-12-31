# DDL must not wait for a transaction that has altered an unrelated table with
# a period.  Our event triggers run after every DDL command.

setup
{
    SET client_min_messages TO warning;
    CREATE EXTENSION IF NOT EXISTS periods;
    CREATE TABLE a (id integer PRIMARY KEY);
    CREATE TABLE b (id integer PRIMARY KEY);
    DO $$
    BEGIN
        PERFORM periods.add_system_time_period('a'), periods.add_system_time_period('b');
        PERFORM periods.add_system_versioning('a');
        PERFORM periods.add_system_versioning('b');
    END;
    $$;
}

teardown
{
    DO $$
    BEGIN
        PERFORM periods.drop_system_versioning('a', purge => true);
        PERFORM periods.drop_system_versioning('b', purge => true);
    END;
    $$;
    DROP TABLE a, b;
    DROP EXTENSION periods;
}

session s1
setup           { BEGIN; }
step s1_alter   { ALTER TABLE a ALTER id SET DEFAULT 1; }
step s1_create  { CREATE TEMP TABLE t (id integer); }
step s1_commit  { COMMIT; }

session s2
setup           { BEGIN; }
step s2_alter   { ALTER TABLE b ALTER id SET DEFAULT 1; }
step s2_create  { CREATE TEMP TABLE t (id integer); }
step s2_grant   { GRANT SELECT ON b TO PUBLIC; }
step s2_drop    { DROP TABLE t; }
step s2_commit  { COMMIT; }

# s2 doesn't wait for s1
permutation s1_alter s2_create s2_grant s2_drop s2_commit s1_commit

# Neither waits for the other, so they can't deadlock
permutation s1_alter s2_alter s1_create s2_create s1_commit s2_commit
