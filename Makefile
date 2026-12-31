MODULES = periods
EXTENSION = periods
DOCS = README.periods

DATA = periods--1.0.sql \
	   periods--1.0--1.1.sql \
	   periods--1.1.sql \
	   periods--1.1--1.2.sql \
	   periods--1.2.sql \
	   periods--1.2--7.0.0.sql \
	   periods--7.0.0--8.0.0.sql \
	   periods--8.0.0.sql

REGRESS = install \
		  system_time_periods \
		  system_versioning \
		  excluded_columns \
		  native_temporal_keys \
		  drop_protection \
		  rename_following \
		  health_checks \
		  acl \
		  issues \
		  beeswax \
		  bugfixes \
		  security \
		  uninstall \
		  upgrade

# These need more than one session
ISOLATION = unrelated_ddl \
			stale_snapshot \
			history_table_period \
			disabled_trigger

PG_CONFIG = pg_config
PGXS := $(shell $(PG_CONFIG) --pgxs)
include $(PGXS)
