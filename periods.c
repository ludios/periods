#include "postgres.h"
#include "fmgr.h"

#include "access/attmap.h"
#include "access/htup_details.h"
#include "access/table.h"
#include "access/xact.h"
#include "catalog/pg_class.h"
#include "catalog/pg_inherits.h"
#include "catalog/pg_proc.h"
#include "catalog/pg_type.h"
#include "commands/extension.h"
#include "commands/tablecmds.h"
#include "commands/trigger.h"
#include "datatype/timestamp.h"
#include "executor/executor.h"
#include "executor/spi.h"
#include "miscadmin.h"
#include "nodes/bitmapset.h"
#include "parser/parse_relation.h"
#include "rewrite/rewriteHandler.h"
#include "storage/lmgr.h"
#include "tcop/deparse_utility.h"
#include "utils/acl.h"
#include "utils/aclchk_internal.h"
#include "utils/array.h"
#include "utils/builtins.h"
#include "utils/date.h"
#include "utils/datum.h"
#include "utils/elog.h"
#include "utils/fmgrprotos.h"
#include "utils/lsyscache.h"
#include "utils/memutils.h"
#include "utils/rel.h"
#include "utils/snapmgr.h"
#include "utils/syscache.h"
#include "utils/timestamp.h"
#include "utils/usercontext.h"

#if PG_VERSION_NUM < 180000
#error "periods requires PostgreSQL 18 or later"
#endif

PG_MODULE_MAGIC;

PGDLLEXPORT Datum generated_always_as_row_start_end(PG_FUNCTION_ARGS);
PGDLLEXPORT Datum write_history(PG_FUNCTION_ARGS);
PGDLLEXPORT Datum truncate_system_versioning(PG_FUNCTION_ARGS);
PGDLLEXPORT Datum call_internal_function(PG_FUNCTION_ARGS);
PGDLLEXPORT Datum require_table_owner(PG_FUNCTION_ARGS);
PGDLLEXPORT Datum execute_as_owner(PG_FUNCTION_ARGS);
PGDLLEXPORT Datum grant_targets(PG_FUNCTION_ARGS);
PGDLLEXPORT Datum in_extension_script(PG_FUNCTION_ARGS);
PGDLLEXPORT Datum outer_user(PG_FUNCTION_ARGS);

PG_FUNCTION_INFO_V1(generated_always_as_row_start_end);
PG_FUNCTION_INFO_V1(write_history);
PG_FUNCTION_INFO_V1(truncate_system_versioning);
PG_FUNCTION_INFO_V1(call_internal_function);
PG_FUNCTION_INFO_V1(require_table_owner);
PG_FUNCTION_INFO_V1(execute_as_owner);
PG_FUNCTION_INFO_V1(grant_targets);
PG_FUNCTION_INFO_V1(in_extension_script);
PG_FUNCTION_INFO_V1(outer_user);

/* Define some SQLSTATEs that might not exist */
#define ERRCODE_INVALID_ROW_VERSION MAKE_SQLSTATE('2','2','0','1','H')

/* We use these a lot, so make aliases for them */
#define TRANSACTION_TSTZ TimestampTzGetDatum(GetCurrentTransactionStartTimestamp())
#define TRANSACTION_TS   DirectFunctionCall1(timestamptz_timestamp, TRANSACTION_TSTZ)
#define TRANSACTION_DATE DateADTGetDatum(GetSQLCurrentDate())

#define INFINITE_TSTZ    TimestampTzGetDatum(DT_NOEND)
#define INFINITE_TS      TimestampGetDatum(DT_NOEND)
#define INFINITE_DATE    DateADTGetDatum(DATEVAL_NOEND)

static void GetPeriodColumnNames(Relation rel, char *period_name, char **start_name, char **end_name) {
	int            ret;
	Datum          values[2];
	SPITupleTable *tuptable;
	bool           is_null;
	Datum          dat;
	MemoryContext  mcxt = CurrentMemoryContext; /* The context outside of SPI */

	const char *sql =
	    "SELECT p.start_column_name, p.end_column_name "
	    "FROM periods.periods AS p "
	    "WHERE (p.table_name, p.period_name) = ($1, $2)";
	static SPIPlanPtr qplan = NULL;

	if (SPI_connect() != SPI_OK_CONNECT) {
		elog(ERROR, "SPI_connect failed");
	}

	/*
	 * Query the periods table to get the start and end columns.
	 * Cache the plan if we haven't already.
	 */
	if (qplan == NULL) {
		Oid types[2] = {OIDOID, NAMEOID};

		qplan = SPI_prepare(sql, 2, types);
		if (qplan == NULL) {
			elog(ERROR, "SPI_prepare returned %s for %s",
			     SPI_result_code_string(SPI_result), sql);
		}

		ret = SPI_keepplan(qplan);
		if (ret != 0) {
			elog(ERROR, "SPI_keepplan returned %s", SPI_result_code_string(ret));
		}
	}

	values[0] = ObjectIdGetDatum(rel->rd_id);
	values[1] = CStringGetDatum(period_name);
	ret = SPI_execute_plan(qplan, values, NULL, true, 0);
	if (ret != SPI_OK_SELECT) {
		elog(ERROR, "SPI_execute returned %s", SPI_result_code_string(ret));
	}

	/* Make sure we got one */
	if (SPI_processed == 0) {
		ereport(ERROR,
		        (errmsg("period \"%s\" not found on table \"%s\"",
		                period_name,
		                RelationGetRelationName(rel))));
	}

	/* There is a unique constraint so there shouldn't be more than 1 row */
	Assert(SPI_processed == 1);

	/*
	 * Get the names from the result tuple.  We copy them into the original
	 * context so they don't get wiped out by SPI_finish().
	 */
	tuptable = SPI_tuptable;

	dat = SPI_getbinval(tuptable->vals[0], tuptable->tupdesc, 1, &is_null);
	if (is_null) {
		elog(ERROR, "unexpected NULL start column name for period \"%s\"", period_name);
	}
	*start_name = MemoryContextStrdup(mcxt, NameStr(*(DatumGetName(dat))));

	dat = SPI_getbinval(tuptable->vals[0], tuptable->tupdesc, 2, &is_null);
	if (is_null) {
		elog(ERROR, "unexpected NULL end column name for period \"%s\"", period_name);
	}
	*end_name = MemoryContextStrdup(mcxt, NameStr(*(DatumGetName(dat))));

	/* All done with SPI */
	if (SPI_finish() != SPI_OK_FINISH) {
		elog(ERROR, "SPI_finish failed");
	}
}

/*
 * Check if the only columns changed in an UPDATE are columns that the user is
 * excluding from SYSTEM VERSIONING. One possible use case for this is a
 * "last_login timestamptz" column on a user table.  Arguably, this column
 * should be in another table, but users have requested the feature so let's do
 * it.
 */
static bool OnlyExcludedColumnsChanged(Relation rel, HeapTuple old_row, HeapTuple new_row) {
	int           ret;
	int           i;
	uint64        row;
	Datum         values[1];
	TupleDesc     tupdesc          = RelationGetDescr(rel);
	Bitmapset    *excluded_attnums = NULL;
	MemoryContext mcxt             = CurrentMemoryContext; /* The context outside of SPI */

	/*
	 * The period's own bound columns are never treated as excluded, whatever
	 * the catalog says: the SQL API rejects them since 7.0.0, but rows written
	 * by older versions (or restored from a dump of one) may still carry them,
	 * and honoring those would let updates forge the bounds with no history.
	 */
	const char *sql =
	    "SELECT u.name "
	    "FROM periods.system_time_periods AS stp "
	    "JOIN periods.periods AS p ON (p.table_name, p.period_name) = (stp.table_name, stp.period_name) "
	    "CROSS JOIN unnest(stp.excluded_column_names) AS u (name) "
	    "WHERE stp.table_name = $1 "
	    "AND u.name NOT IN (p.start_column_name, p.end_column_name)";
	static SPIPlanPtr qplan = NULL;

	if (SPI_connect() != SPI_OK_CONNECT) {
		elog(ERROR, "SPI_connect failed");
	}

	/*
	 * Get the excluded column names.
	 * Cache the plan if we haven't already.
	 */
	if (qplan == NULL) {
		Oid types[1] = {OIDOID};

		qplan = SPI_prepare(sql, 1, types);
		if (qplan == NULL) {
			elog(ERROR, "SPI_prepare returned %s for %s",
			     SPI_result_code_string(SPI_result), sql);
		}

		ret = SPI_keepplan(qplan);
		if (ret != 0) {
			elog(ERROR, "SPI_keepplan returned %s", SPI_result_code_string(ret));
		}
	}

	values[0] = ObjectIdGetDatum(rel->rd_id);
	ret = SPI_execute_plan(qplan, values, NULL, true, 0);
	if (ret != SPI_OK_SELECT) {
		elog(ERROR, "SPI_execute returned %s", SPI_result_code_string(ret));
	}

	/* Construct a bitmap of excluded attnums */
	if (SPI_processed > 0 && SPI_tuptable != NULL) {
		TupleDesc spitupdesc = SPI_tuptable->tupdesc;
		bool      isnull;

		for (row = 0; row < SPI_processed; row++) {
			HeapTuple tuple = SPI_tuptable->vals[row];
			Datum     attdatum;
			char     *attname;
			int16     attnum;

			/* Get the attnum from the column name */
			attdatum = SPI_getbinval(tuple, spitupdesc, 1, &isnull);
			if (isnull) {
				elog(ERROR, "unexpected NULL excluded column name");
			}
			attname = NameStr(*(DatumGetName(attdatum)));
			attnum  = SPI_fnumber(tupdesc, attname);

			/* Make sure it's valid (should always be) */
			if (attnum == SPI_ERROR_NOATTRIBUTE) {
				ereport(ERROR,
				        (errcode(ERRCODE_UNDEFINED_COLUMN),
				         errmsg("column \"%s\" does not exist", attname)));
			}

			/* Just ignore system columns (should never happen) */
			if (attnum < 0) {
				continue;
			}

			/* Add it to the bitmap set */
			excluded_attnums = bms_add_member(excluded_attnums, attnum);
		}

		/*
		 * If we have excluded columns, move the bitmapset out of the SPI
		 * context.
		 */
		if (excluded_attnums != NULL) {
			MemoryContext spicontext = MemoryContextSwitchTo(mcxt);
			excluded_attnums = bms_copy(excluded_attnums);
			MemoryContextSwitchTo(spicontext);
		}
	}

	/* Don't need SPI anymore */
	if (SPI_finish() != SPI_OK_FINISH) {
		elog(ERROR, "SPI_finish failed");
	}

	/* If there are no excluded columns, then we're done */
	if (excluded_attnums == NULL) {
		return false;
	}

	for (i = 1; i <= tupdesc->natts; i++) {
		Form_pg_attribute attr = TupleDescAttr(tupdesc, i-1);
		Datum old_datum, new_datum;
		bool  old_isnull, new_isnull;

		/* Ignore if deleted column */
		if (attr->attisdropped) {
			continue;
		}

		/*
		 * Ignore if generated column.  It changes only if a column that it
		 * depends on does, and a BEFORE trigger can't see its new value yet.
		 */
		if (attr->attgenerated != '\0') {
			continue;
		}

		/* Ignore if excluded column */
		if (bms_is_member(i, excluded_attnums)) {
			continue;
		}

		old_datum = SPI_getbinval(old_row, tupdesc, i, &old_isnull);
		new_datum = SPI_getbinval(new_row, tupdesc, i, &new_isnull);

		/*
		 * If one value is NULL and other is not, then they are certainly not
		 * equal.
		 */
		if (old_isnull != new_isnull) {
			return false;
		}

		/* If both are NULL, they can be considered equal. */
		if (old_isnull) {
			continue;
		}

		/*
		 * Do a fairly strict binary comparison of the values.  An AFTER trigger
		 * can see a value compressed or out of line which is unchanged and
		 * wasn't stored like that when the BEFORE trigger saw it.  So if the
		 * stored forms differ, compare the uncompressed values.
		 */
		if (!datumIsEqual(old_datum, new_datum, attr->attbyval, attr->attlen) &&
		    !datum_image_eq(old_datum, new_datum, attr->attbyval, attr->attlen)) {
			return false;
		}
	}

	return true;
}

/*
 * Get the oid of the history table.  If this table does not have a system_time
 * period an error is raised.  If it doesn't have SYSTEM VERSIONING, then
 * InvalidOid is returned.
 */
static Oid GetHistoryTable(Relation rel) {
	int            ret;
	Datum          values[1];
	Oid            result;
	SPITupleTable *tuptable;
	bool           is_null;

	const char *sql =
	    "SELECT history_table_name::oid "
	    "FROM periods.system_versioning AS sv "
	    "WHERE sv.table_name = $1";
	static SPIPlanPtr qplan = NULL;

	if (SPI_connect() != SPI_OK_CONNECT) {
		elog(ERROR, "SPI_connect failed");
	}

	/*
	 * Check existence in system_versioning table.
	 * Cache the plan if we haven't already.
	 */
	if (qplan == NULL) {
		Oid types[1] = {OIDOID};

		qplan = SPI_prepare(sql, 1, types);
		if (qplan == NULL) {
			elog(ERROR, "SPI_prepare returned %s for %s",
			     SPI_result_code_string(SPI_result), sql);
		}

		ret = SPI_keepplan(qplan);
		if (ret != 0) {
			elog(ERROR, "SPI_keepplan returned %s", SPI_result_code_string(ret));
		}
	}

	/*
	 * SYSTEM VERSIONING can be newer than the snapshot of a REPEATABLE READ
	 * transaction.  The transaction must write history nevertheless, so look at
	 * the latest state, as PostgreSQL does in its own catalogs.
	 */
	values[0] = ObjectIdGetDatum(rel->rd_id);
	ret = SPI_execute_snapshot(qplan, values, NULL,
	                           IsolationUsesXactSnapshot() ? GetLatestSnapshot() : InvalidSnapshot,
	                           InvalidSnapshot, true, false, 0);
	if (ret != SPI_OK_SELECT) {
		elog(ERROR, "SPI_execute returned %s", SPI_result_code_string(ret));
	}

	/* Did we get one? */
	if (SPI_processed == 0) {
		if (SPI_finish() != SPI_OK_FINISH) {
			elog(ERROR, "SPI_finish failed");
		}
		return InvalidOid;
	}

	/* There is a unique constraint so there shouldn't be more than 1 row */
	Assert(SPI_processed == 1);

	/* Get oid from results */
	tuptable = SPI_tuptable;
	result = DatumGetObjectId(SPI_getbinval(tuptable->vals[0], tuptable->tupdesc, 1, &is_null));
	if (is_null) {
		elog(ERROR, "unexpected NULL history table name");
	}

	if (SPI_finish() != SPI_OK_FINISH) {
		elog(ERROR, "SPI_finish failed");
	}

	return result;
}

static Datum GetRowStart(Oid typeid) {
	switch (typeid) {
		case TIMESTAMPTZOID:
			return TRANSACTION_TSTZ;
		case TIMESTAMPOID:
			return TRANSACTION_TS;
		case DATEOID:
			return TRANSACTION_DATE;
		default:
			elog(ERROR, "unexpected type: %d", typeid);
			return 0; /* keep compiler quiet */
	}
}

static Datum GetRowEnd(Oid typeid) {
	switch (typeid) {
		case TIMESTAMPTZOID:
			return INFINITE_TSTZ;
		case TIMESTAMPOID:
			return INFINITE_TS;
		case DATEOID:
			return INFINITE_DATE;
		default:
			elog(ERROR, "unexpected type: %d", typeid);
			return 0; /* keep compiler quiet */
	}
}

static int CompareWithCurrentDatum(Oid typeid, Datum value) {
	switch (typeid) {
		case TIMESTAMPTZOID:
			return DatumGetInt32(DirectFunctionCall2(timestamp_cmp, value, TRANSACTION_TSTZ));

		case TIMESTAMPOID:
			return DatumGetInt32(DirectFunctionCall2(timestamp_cmp, value, TRANSACTION_TS));

		case DATEOID:
			return DatumGetInt32(DirectFunctionCall2(date_cmp, value, TRANSACTION_DATE));

		default:
			elog(ERROR, "unexpected type: %d", typeid);
			return 0; /* keep compiler quiet */
	}
}

static int CompareWithInfiniteDatum(Oid typeid, Datum value) {
	switch (typeid) {
		case TIMESTAMPTZOID:
			return DatumGetInt32(DirectFunctionCall2(timestamp_cmp, value, INFINITE_TSTZ));

		case TIMESTAMPOID:
			return DatumGetInt32(DirectFunctionCall2(timestamp_cmp, value, INFINITE_TS));

		case DATEOID:
			return DatumGetInt32(DirectFunctionCall2(date_cmp, value, INFINITE_DATE));

		default:
			elog(ERROR, "unexpected type: %d", typeid);
			return 0; /* keep compiler quiet */
	}
}

Datum generated_always_as_row_start_end(PG_FUNCTION_ARGS) {
	TriggerData *trigdata = castNode(TriggerData, fcinfo->context);
	const char  *funcname = "generated_always_as_row_start_end";
	Relation     rel;
	HeapTuple    new_row;
	TupleDesc    new_tupdesc;
	Datum        values[2];
	bool         nulls[2];
	int          columns[2];
	char        *start_name, *end_name;
	int16        start_num, end_num;
	Oid          typeid;

	/*
	 * Make sure this is being called as an BEFORE ROW trigger.  Note:
	 * translatable error strings are shared with ri_triggers.c, so resist the
	 * temptation to fold the function name into them.
	 */
	if (!CALLED_AS_TRIGGER(fcinfo)) {
		ereport(ERROR,
		        (errcode(ERRCODE_E_R_I_E_TRIGGER_PROTOCOL_VIOLATED),
		         errmsg("function \"%s\" was not called by trigger manager",
		                funcname)));
	}

	if (!TRIGGER_FIRED_BEFORE(trigdata->tg_event) ||
	    !TRIGGER_FIRED_FOR_ROW(trigdata->tg_event)) {
		ereport(ERROR,
		        (errcode(ERRCODE_E_R_I_E_TRIGGER_PROTOCOL_VIOLATED),
		         errmsg("function \"%s\" must be fired BEFORE ROW",
		                funcname)));
	}

	/* Get Relation information */
	rel         = trigdata->tg_relation;
	new_tupdesc = RelationGetDescr(rel);

	/* Get the new data that was inserted/updated */
	if (TRIGGER_FIRED_BY_INSERT(trigdata->tg_event)) {
		new_row = trigdata->tg_trigtuple;
	} else if (TRIGGER_FIRED_BY_UPDATE(trigdata->tg_event)) {
		HeapTuple old_row;

		old_row = trigdata->tg_trigtuple;
		new_row = trigdata->tg_newtuple;

		/* Don't change anything if only excluded columns are being updated. */
		if (OnlyExcludedColumnsChanged(rel, old_row, new_row)) {
			return PointerGetDatum(new_row);
		}
	} else {
		ereport(ERROR,
		        (errcode(ERRCODE_E_R_I_E_TRIGGER_PROTOCOL_VIOLATED),
		         errmsg("function \"%s\" must be fired for INSERT or UPDATE",
		                funcname)));
		new_row = NULL; /* keep compiler quiet */
	}

	GetPeriodColumnNames(rel, "system_time", &start_name, &end_name);

	/* Get the column numbers and type */
	start_num = SPI_fnumber(new_tupdesc, start_name);
	end_num   = SPI_fnumber(new_tupdesc, end_name);
	typeid    = SPI_gettypeid(new_tupdesc, start_num);

	columns[0] = start_num;
	values[0]  = GetRowStart(typeid);
	nulls[0]   = false;
	columns[1] = end_num;
	values[1]  = GetRowEnd(typeid);
	nulls[1]   = false;
	new_row    = heap_modify_tuple_by_cols(new_row, new_tupdesc, 2, columns, values, nulls);

	return PointerGetDatum(new_row);
}

/*
 * Raise an error unless a history table is a regular table, which is all that
 * the functions below can write to.  add_system_versioning() doesn't accept
 * anything else, but did so before version 7.0.0.
 */
static void RequireRegularTable(Relation rel) {
	if (rel->rd_rel->relkind != RELKIND_RELATION) {
		ereport(ERROR,
		        (errcode(ERRCODE_WRONG_OBJECT_TYPE),
		         errmsg("history table \"%s\" is not a regular table",
		                RelationGetRelationName(rel))));
	}
}

/*
 * Compute the value of a virtual generated column, which isn't stored in the
 * table.
 *
 * rel:     the table.
 * attnum:  the number of the column.
 * slot:    a row of the table.
 * estate:  the executor state in which to do it.  The result lives until this
 *          is freed.
 * is_null: gets whether the value is NULL.
 *
 * Returns the value.
 */
static Datum ComputeVirtualColumn(Relation rel, AttrNumber attnum, TupleTableSlot *slot, EState *estate, bool *is_null) {
	Expr         *expr     = (Expr *) build_generation_expression(rel, attnum);
	ExprState    *state    = ExecPrepareExpr(expr, estate);
	ExprContext  *econtext = GetPerTupleExprContext(estate);
	MemoryContext oldcxt   = MemoryContextSwitchTo(estate->es_query_cxt);
	Datum         result;

	econtext->ecxt_scantuple = slot;
	result = ExecEvalExpr(state, econtext, is_null);
	MemoryContextSwitchTo(oldcxt);

	return result;
}

/*
 * Insert a row into a history table.
 *
 * The owner of the table may have given it triggers, constraints and indexes,
 * and with them functions that run for each new row.  Those must not run with
 * the privileges of the extension's owner, which write_history() has, so this
 * switches to the owner of the table.  But we grant that role only SELECT on
 * the table.  So do what the workers of logical replication do, and insert the row
 * without an INSERT statement: this doesn't check privileges, and also ignores
 * row-level security, rules and statement-level triggers.
 *
 * base_rel:    the table with SYSTEM VERSIONING.
 * base_slot:   the row, as it was in that table.
 * history_rel: the history table, locked by the caller.
 * end_name:    the name of the column in which the period ends.
 * end:         the end of the row's validity, to store in that column.
 */
static void InsertIntoHistory(Relation base_rel, TupleTableSlot *base_slot, Relation history_rel, char *end_name, Datum end) {
	TupleDesc       base_tupledesc    = RelationGetDescr(base_rel);
	TupleDesc       history_tupledesc = RelationGetDescr(history_rel);
	int             end_num           = SPI_fnumber(history_tupledesc, end_name);
	AttrMap        *map;
	Oid             save_userid;
	int             save_sec_context;
	EState         *estate;
	RangeTblEntry  *rte;
	List           *perminfos = NIL;
	ResultRelInfo  *result_rel;
	TupleTableSlot *slot;
	int             i;

	if (end_num <= 0) {
		elog(ERROR, "column \"%s\" not found in history table \"%s\"",
		     end_name, RelationGetRelationName(history_rel));
	}

	/* The columns can be at other positions (https://github.com/xocolatl/periods/issues/5) */
	map = build_attrmap_by_name(base_tupledesc, history_tupledesc, false);

	GetUserIdAndSecContext(&save_userid, &save_sec_context);
	SetUserIdAndSecContext(history_rel->rd_rel->relowner,
	                       save_sec_context | SECURITY_LOCAL_USERID_CHANGE);

	/* The least that the executor needs in order to insert a row into a table */
	estate           = CreateExecutorState();
	rte              = makeNode(RangeTblEntry);
	rte->rtekind     = RTE_RELATION;
	rte->relid       = RelationGetRelid(history_rel);
	rte->relkind     = history_rel->rd_rel->relkind;
	rte->rellockmode = RowExclusiveLock;
	addRTEPermissionInfo(&perminfos, rte);
	ExecInitRangeTable(estate, list_make1(rte), perminfos, bms_make_singleton(1));

	result_rel = makeNode(ResultRelInfo);
	InitResultRelInfo(result_rel, history_rel, 1, NULL, 0);
	estate->es_opened_result_relations = lappend(estate->es_opened_result_relations, result_rel);
	estate->es_output_cid              = GetCurrentCommandId(true);

	/* Build the row */
	slot = ExecInitExtraTupleSlot(estate, history_tupledesc, &TTSOpsVirtual);
	slot_getallattrs(base_slot);
	for (i = 0; i < history_tupledesc->natts; i++) {
		AttrNumber base_num = map->attnums[i]; /* 0 if the history table's column was dropped */

		if (base_num == 0) {
			slot->tts_values[i] = (Datum) 0;
			slot->tts_isnull[i] = true;
		} else if (TupleDescAttr(base_tupledesc, base_num-1)->attgenerated == ATTRIBUTE_GENERATED_VIRTUAL) {
			slot->tts_values[i] = ComputeVirtualColumn(base_rel, base_num, base_slot, estate, &slot->tts_isnull[i]);
		} else {
			slot->tts_values[i] = base_slot->tts_values[base_num-1];
			slot->tts_isnull[i] = base_slot->tts_isnull[base_num-1];
		}
	}
	slot->tts_values[end_num-1] = end;
	slot->tts_isnull[end_num-1] = false;
	ExecStoreVirtualTuple(slot);

	/* Insert it, and fire the row-level triggers */
	AfterTriggerBeginQuery();
	ExecOpenIndices(result_rel, false);
	ExecSimpleRelationInsert(result_rel, estate, slot);
	ExecCloseIndices(result_rel);
	AfterTriggerEndQuery(estate);

	ExecCloseTrigTargetRelations(estate);
	ExecResetTupleTable(estate->es_tupleTable, false);
	FreeExecutorState(estate);

	SetUserIdAndSecContext(save_userid, save_sec_context);
}

Datum write_history(PG_FUNCTION_ARGS) {
	TriggerData *trigdata = castNode(TriggerData, fcinfo->context);
	const char  *funcname = "write_history";
	Relation     rel;
	HeapTuple    old_row, new_row;
	TupleDesc    tupledesc;
	char        *start_name, *end_name;
	int16        start_num, end_num;
	Oid          typeid;
	bool         is_null;
	Datum        old_start_datum;
	Oid          history_id;
	int          cmp;

	/*
	 * Make sure this is being called as an AFTER ROW trigger.  Note:
	 * translatable error strings are shared with ri_triggers.c, so resist the
	 * temptation to fold the function name into them.
	 */
	if (!CALLED_AS_TRIGGER(fcinfo)) {
		ereport(ERROR,
		        (errcode(ERRCODE_E_R_I_E_TRIGGER_PROTOCOL_VIOLATED),
		         errmsg("function \"%s\" was not called by trigger manager",
		                funcname)));
	}

	if (!TRIGGER_FIRED_AFTER(trigdata->tg_event) ||
	    !TRIGGER_FIRED_FOR_ROW(trigdata->tg_event)) {
		ereport(ERROR,
		        (errcode(ERRCODE_E_R_I_E_TRIGGER_PROTOCOL_VIOLATED),
		         errmsg("function \"%s\" must be fired AFTER ROW",
		                funcname)));
	}

	/* Get Relation information */
	rel       = trigdata->tg_relation;
	tupledesc = RelationGetDescr(rel);

	/* Get the old data that was updated/deleted */
	if (TRIGGER_FIRED_BY_INSERT(trigdata->tg_event)) {
		old_row = NULL; /* keep compiler quiet */
		new_row = trigdata->tg_trigtuple;
	} else if (TRIGGER_FIRED_BY_UPDATE(trigdata->tg_event)) {
		old_row = trigdata->tg_trigtuple;
		new_row = trigdata->tg_newtuple;

		/* If only excluded columns have changed, don't write history. */
		if (OnlyExcludedColumnsChanged(rel, old_row, new_row)) {
			return PointerGetDatum(NULL);
		}
	} else if (TRIGGER_FIRED_BY_DELETE(trigdata->tg_event)) {
		old_row = trigdata->tg_trigtuple;
		new_row = NULL; /* keep compiler quiet */
	} else {
		ereport(ERROR,
		        (errcode(ERRCODE_E_R_I_E_TRIGGER_PROTOCOL_VIOLATED),
		         errmsg("function \"%s\" must be fired for INSERT or UPDATE or DELETE",
		                funcname)));
		old_row = NULL; /* keep compiler quiet */
		new_row = NULL; /* keep compiler quiet */
	}

	GetPeriodColumnNames(rel, "system_time", &start_name, &end_name);

	/* Get the column numbers and type */
	start_num = SPI_fnumber(tupledesc, start_name);
	end_num   = SPI_fnumber(tupledesc, end_name);
	typeid    = SPI_gettypeid(tupledesc, start_num);

	/*
	 * Validate that the period columns haven't been modified.  This can happen
	 * with a trigger executed after generated_always_as_row_start_end().
	 */
	if (TRIGGER_FIRED_BY_INSERT(trigdata->tg_event) ||
	    TRIGGER_FIRED_BY_UPDATE(trigdata->tg_event)) {
		Datum start_datum;
		Datum end_datum;
		bool  start_is_null;
		bool  end_is_null;

		start_datum = SPI_getbinval(new_row, tupledesc, start_num, &start_is_null);
		end_datum   = SPI_getbinval(new_row, tupledesc, end_num,   &end_is_null);

		/* Should be impossible, but the columns must never be NULL */
		if (start_is_null || end_is_null) {
			elog(ERROR, "unexpected NULL in period bound columns");
		}

		if (CompareWithCurrentDatum(typeid, start_datum) != 0) {
			ereport(ERROR,
			        (errcode(ERRCODE_GENERATED_ALWAYS),
			         errmsg("cannot insert or update column \"%s\"", start_name),
			         errdetail("Column \"%s\" is GENERATED ALWAYS AS ROW START", start_name)));
		}

		if (CompareWithInfiniteDatum(typeid, end_datum) != 0) {
			ereport(ERROR,
			        (errcode(ERRCODE_GENERATED_ALWAYS),
			         errmsg("cannot insert or update column \"%s\"", end_name),
			         errdetail("Column \"%s\" is GENERATED ALWAYS AS ROW END", end_name)));
		}

		/*
		 * If this is an INSERT, then we're done because there is no history to
		 * write.
		 */
		if (TRIGGER_FIRED_BY_INSERT(trigdata->tg_event)) {
			return PointerGetDatum(NULL);
		}
	}

	/* Compare the OLD row's start with the transaction start */
	old_start_datum = SPI_getbinval(old_row, tupledesc, start_num, &is_null);
	if (is_null) {
		elog(ERROR, "unexpected NULL in period start column");
	}
	cmp = CompareWithCurrentDatum(typeid, old_start_datum);

	/*
	 * Don't do anything more if the start time is still the same.
	 *
	 * DELETE: SQL:2016 13.4 GR 15)a)iii)2)
	 * UPDATE: SQL:2016 15.13 GR 9)a)iii)2)
	 */
	if (cmp == 0) {
		return PointerGetDatum(NULL);
	}

	/*
	 * There is a weird case in READ UNCOMMITTED and READ COMMITTED where a
	 * transaction can UPDATE/DELETE a row created by a transaction that
	 * started later.  In effect, system-versioned tables must be run at the
	 * SERIALIZABLE level and so if we come across such an anomaly, we give an
	 * invalid row version error, per spec.
	 *
	 * DELETE: SQL:2016 13.4 GR 15)a)iii)1)
	 * UPDATE: SQL:2016 15.13 GR 9)a)iii)1)
	 */
	if (cmp > 0) {
		ereport(ERROR,
		        (errcode(ERRCODE_INVALID_ROW_VERSION),
		         errmsg("invalid row version"),
		         errdetail("The row being updated or deleted was created after this transaction started."),
		         errhint("The transaction might succeed if retried.")));
	}

	/*
	 * If this table does not have SYSTEM VERSIONING, there is nothing else to
	 * be done.
	 */
	history_id = GetHistoryTable(rel);
	if (OidIsValid(history_id)) {
		Relation history_rel = table_open(history_id, RowExclusiveLock);

		RequireRegularTable(history_rel);
		InsertIntoHistory(rel, trigdata->tg_trigslot, history_rel, end_name, GetRowStart(typeid));

		/* Keep the lock until end of transaction */
		table_close(history_rel, NoLock);
	}

	return PointerGetDatum(NULL);
}

Datum truncate_system_versioning(PG_FUNCTION_ARGS) {
	TriggerData *trigdata = castNode(TriggerData, fcinfo->context);
	const char  *funcname = "truncate_system_versioning";
	Oid          history_id;

	if (!CALLED_AS_TRIGGER(fcinfo)) {
		ereport(ERROR,
		        (errcode(ERRCODE_E_R_I_E_TRIGGER_PROTOCOL_VIOLATED),
		         errmsg("function \"%s\" was not called by trigger manager",
		                funcname)));
	}

	if (!TRIGGER_FIRED_AFTER(trigdata->tg_event) ||
	    !TRIGGER_FIRED_BY_TRUNCATE(trigdata->tg_event)) {
		ereport(ERROR,
		        (errcode(ERRCODE_E_R_I_E_TRIGGER_PROTOCOL_VIOLATED),
		         errmsg("function \"%s\" must be fired AFTER TRUNCATE",
		                funcname)));
	}

	history_id = GetHistoryTable(trigdata->tg_relation);
	if (OidIsValid(history_id)) {
		List     *rels          = NIL;
		List     *relids        = NIL;
		List     *relids_logged = NIL;
		ListCell *lc;
		Relation  history_rel;
		Oid       save_userid;
		int       save_sec_context;

		/* Like TRUNCATE, include the tables that inherit from the history table */
		LockRelationOid(history_id, AccessExclusiveLock);
		foreach(lc, find_all_inheritors(history_id, AccessExclusiveLock, NULL)) {
			Oid      relid = lfirst_oid(lc);
			Relation rel   = table_open(relid, NoLock);

			/* Nobody can read a temporary table of another session */
			if (RELATION_IS_OTHER_TEMP(rel)) {
				table_close(rel, NoLock);
				continue;
			}

			RequireRegularTable(rel);
			CheckTableNotInUse(rel, "TRUNCATE");
			rels   = lappend(rels, rel);
			relids = lappend_oid(relids, relid);
			if (RelationIsLogicallyLogged(rel)) {
				relids_logged = lappend_oid(relids_logged, relid);
			}
		}

		/*
		 * This fires the TRUNCATE triggers of the history table.  As in
		 * InsertIntoHistory(), they must run as the owner of that table, whom we
		 * don't grant the privilege to TRUNCATE it.  This doesn't check that.
		 */
		history_rel = linitial(rels);
		Assert(RelationGetRelid(history_rel) == history_id);
		GetUserIdAndSecContext(&save_userid, &save_sec_context);
		SetUserIdAndSecContext(history_rel->rd_rel->relowner,
		                       save_sec_context | SECURITY_LOCAL_USERID_CHANGE);
		ExecuteTruncateGuts(rels, relids, relids_logged, DROP_RESTRICT, false, false);
		SetUserIdAndSecContext(save_userid, save_sec_context);

		/* Keep the locks until end of transaction */
		foreach(lc, rels) {
			table_close((Relation) lfirst(lc), NoLock);
		}
	}

	return PointerGetDatum(NULL);
}

/*
 * Find the internal function behind one of the extension's public functions: it
 * is in the same schema, has the same name with "_" in front, and takes the OID
 * of a role followed by the arguments of the public function.
 *
 * public_oid: the public function.
 * finfo:      gets the information for calling the internal function.
 * mcxt:       where to keep that information.
 */
static void LookupInternalFunction(Oid public_oid, FmgrInfo *finfo, MemoryContext mcxt) {
	HeapTuple    tuple;
	Form_pg_proc form;
	NameData     name;
	Oid          argtypes[FUNC_MAX_ARGS];
	int          nargs;
	Oid          internal_oid;

	tuple = SearchSysCache1(PROCOID, ObjectIdGetDatum(public_oid));
	if (!HeapTupleIsValid(tuple)) {
		elog(ERROR, "cache lookup failed for function %u", public_oid);
	}
	form = (Form_pg_proc) GETSTRUCT(tuple);

	namestrcpy(&name, psprintf("_%s", NameStr(form->proname)));
	nargs = form->pronargs + 1;
	Assert(nargs <= FUNC_MAX_ARGS);
	argtypes[0] = OIDOID;
	memcpy(&argtypes[1], form->proargtypes.values, form->pronargs * sizeof(Oid));

	internal_oid = GetSysCacheOid3(PROCNAMEARGSNSP, Anum_pg_proc_oid,
	                               NameGetDatum(&name),
	                               PointerGetDatum(buildoidvector(argtypes, nargs)),
	                               ObjectIdGetDatum(form->pronamespace));
	if (!OidIsValid(internal_oid)) {
		elog(ERROR, "could not find the internal function \"%s\"", NameStr(name));
	}

	ReleaseSysCache(tuple);
	fmgr_info_cxt(internal_oid, finfo, mcxt);
}

/*
 * The body of every public function that changes our catalogs: call the internal
 * function behind it with the OID of the current role, followed by the same
 * arguments, and return its result.
 *
 * The internal function is SECURITY DEFINER.  Such a function can't find out
 * which role called it, and has to know that in order to check whether the role
 * owns the table.  This function runs as its caller, so it can tell.  The
 * internal function trusts its first argument, so nobody else may call it.
 * This doesn't need the privilege to do so, because fmgr doesn't check that.
 */
Datum call_internal_function(PG_FUNCTION_ARGS) {
	LOCAL_FCINFO(internal, FUNC_MAX_ARGS);
	FmgrInfo *finfo = (FmgrInfo *) fcinfo->flinfo->fn_extra;
	Datum     result;

	if (finfo == NULL) {
		finfo = (FmgrInfo *) MemoryContextAlloc(fcinfo->flinfo->fn_mcxt, sizeof(FmgrInfo));
		LookupInternalFunction(fcinfo->flinfo->fn_oid, finfo, fcinfo->flinfo->fn_mcxt);
		fcinfo->flinfo->fn_extra = finfo;
	}

	InitFunctionCallInfoData(*internal, finfo, PG_NARGS() + 1, PG_GET_COLLATION(), NULL, NULL);
	internal->args[0].value  = ObjectIdGetDatum(GetUserId());
	internal->args[0].isnull = false;
	memcpy(&internal->args[1], fcinfo->args, PG_NARGS() * sizeof(NullableDatum));

	result = FunctionCallInvoke(internal);
	fcinfo->isnull = internal->isnull;

	return result;
}

/*
 * Raise an error unless a role may act as the owner of a table, and lock the
 * table so that nobody can change its owner until the end of the transaction.
 *
 * Takes the OIDs of the role and the table.  The role may be NULL only if the
 * table was dropped already.  In that case, this returns normally.
 */
Datum require_table_owner(PG_FUNCTION_ARGS) {
	Oid role     = PG_ARGISNULL(0) ? InvalidOid : PG_GETARG_OID(0);
	Oid table_id = PG_GETARG_OID(1);

	LockRelationOid(table_id, AccessShareLock);

	/* This looks at the latest state, unlike a query in a REPEATABLE READ transaction */
	if (SearchSysCacheExists1(RELOID, ObjectIdGetDatum(table_id)) &&
	    !object_ownercheck(RelationRelationId, table_id, role)) {
		aclcheck_error(ACLCHECK_NOT_OWNER, OBJECT_TABLE, get_rel_name(table_id));
	}

	PG_RETURN_VOID();
}

/*
 * Run an SQL command as the owner of a table, and undo all changes that it made
 * to settings.
 *
 * Takes the OID of the table and the command.
 */
Datum execute_as_owner(PG_FUNCTION_ARGS) {
	Oid         table_id = PG_GETARG_OID(0);
	char       *command  = text_to_cstring(PG_GETARG_TEXT_PP(1));
	HeapTuple   tuple;
	Oid         owner;
	UserContext ucxt;
	int         ret;

	tuple = SearchSysCache1(RELOID, ObjectIdGetDatum(table_id));
	if (!HeapTupleIsValid(tuple)) {
		elog(ERROR, "cache lookup failed for relation %u", table_id);
	}
	owner = ((Form_pg_class) GETSTRUCT(tuple))->relowner;
	ReleaseSysCache(tuple);

	SwitchToUntrustedUser(owner, &ucxt);

	if (SPI_connect() != SPI_OK_CONNECT) {
		elog(ERROR, "SPI_connect failed");
	}
	ret = SPI_execute(command, false, 0);
	if (ret < 0) {
		elog(ERROR, "SPI_execute returned %s for %s", SPI_result_code_string(ret), command);
	}
	if (SPI_finish() != SPI_OK_FINISH) {
		elog(ERROR, "SPI_finish failed");
	}

	RestoreUserContext(&ucxt);

	PG_RETURN_VOID();
}

/*
 * The objects that a GRANT or REVOKE command is about.  With ALL ... IN SCHEMA,
 * those are the objects that exist.
 *
 * Takes a pg_ddl_command.  Returns an array of OIDs, or NULL for any other
 * command.
 */
Datum grant_targets(PG_FUNCTION_ARGS) {
	CollectedCommand *command = (CollectedCommand *) PG_GETARG_POINTER(0);
	List     *objects;
	Datum    *oids;
	ListCell *lc;

	if (command->type != SCT_Grant) {
		PG_RETURN_NULL();
	}

	objects = command->d.grant.istmt->objects;
	oids    = (Datum *) palloc(list_length(objects) * sizeof(Datum));
	foreach(lc, objects) {
		oids[foreach_current_index(lc)] = ObjectIdGetDatum(lfirst_oid(lc));
	}

	PG_RETURN_ARRAYTYPE_P(construct_array_builtin(oids, list_length(objects), OIDOID));
}

/*
 * Whether this runs in the script of a CREATE EXTENSION or ALTER EXTENSION
 * UPDATE command.
 */
Datum in_extension_script(PG_FUNCTION_ARGS) {
	PG_RETURN_BOOL(creating_extension);
}

/*
 * The role that the session acts as.  Only the SQL functions of version 7.0.0
 * use this.  Between the installation of this library and ALTER EXTENSION
 * periods UPDATE, they are still in use.
 */
Datum outer_user(PG_FUNCTION_ARGS) {
	PG_RETURN_OID(GetOuterUserId());
}
