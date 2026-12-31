# Restoring a dump of a database with periods

Turn event triggers off while restoring, as a superuser (PostgreSQL 17 or later):

```sh
PGOPTIONS='-c event_triggers=off' pg_restore -d DATABASE FILE
PGOPTIONS='-c event_triggers=off' psql -d DATABASE -f FILE
```

Otherwise, the extension's event triggers check the restored catalog rows against objects which aren't restored yet, and reject the statements that would create them. All rows are restored either way, but without the option:

- every table with system versioning loses its GRANTs, and so do its history objects;
- if there is a temporal foreign key, primary keys, other constraints and triggers are missing too, including those that write the history.

Don't use `pg_restore -j` if there are temporal foreign keys: `periods.foreign_keys` can load before `periods.unique_keys`, and then its rows are lost.

Checked on 2026-12-31 on PostgreSQL 17.12 and 18.7 with plain and custom dumps: with the option, the constraints, triggers, owners, privileges and rows were the same as in the source.

`pg_upgrade` from 17 to 18 doesn't need the option.
