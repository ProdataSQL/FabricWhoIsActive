# Fabric WhoIsActive
Fabric sp_whoisactive for real-time SQL monitoring.
A monitoring T-SQL script for Fabric DW with output similar to https://whoisactive.com/, which is created and maintained by fellow MCM
<a href="https://github.com/amachanic">Adam Machanic</a>: probably the most widely used and known third-party script for SqlDbEngine.

If you haven't installed sp_WhoIsActive on all your SqlDbEngine instances, it's a must-install. Adam's code is a master class in
design, T-SQL coding and extensibility: a lesson in how to go from a basic script to a Swiss Army knife for instant performance monitoring ;-)

This Fabric DW script just shows exec requests, sessions and SQL Statements. When coming from SqlDbEngine this adds some familiarity to monitoring.

Maybe in the future we will use KQL and Log Analytics, but hopefully we get more DMVs to expand this type of solution.

Features:
- long-running queries
- view query text
- blocking session IDs, including sleeping sessions with open transactions
- optional counts of directly and indirectly blocked sessions
- front-end wait information
- optional transaction start times and lock details
- optional implicit-transaction identification and session settings
- native query labels and statement identifiers
- approximate `percent_complete` and `eta_time` from QueryInsights history (see the warning below)
- filters by session, program, database, login, or host, with wildcards (2.1)
- custom sort order, and logging snapshots to a table (2.1)
- the running procedure's name (`sql_command`), full batch text, and built-in help (2.1)
- `sp_whowasactive`, a companion procedure for query history: what ran, failed, or was running at a given time (2.1)

![sp_whowasactive results on a Fabric Warehouse: a nightly load with succeeded and failed steps, a dashboard query, and a blocked schema change still running](images/sp_whowasactive-demo.png)

*`sp_whowasactive` on a Fabric Warehouse. A nightly load ran: its steps show real CPU
and row counts, and `sql_command` shows the procedure call (with its parameters) behind
each step. One step failed with error 245. A dashboard query ran alongside. Row 1 is a
schema change that is still running, blocked by session 173. QueryInsights hasn't
recorded it yet, so it comes from the [`sp_whoisactive` log](#sp_whowasactive-query-history-21)
with status `Logged`.*

## V2 changes: column consolidation

V2 uses the familiar sp_WhoIsActive column names and focuses live diagnostics on
front-end sessions, transactions, locks, and blocking. It adds optional transaction,
lock, blocking-chain, and session-setting diagnostics (as JSON), keeps counters that
Fabric cannot report as `NULL`, and keeps the history-based ETA as an approximate
estimate (`@get_eta`). Fabric identifiers `query_hash`, `query_plan_hash`, `label`,
and `dist_statement_id` are included.

See [V2 changes](V2-changes.md) for the column changes, fixes, and how the ETA is kept safe.

## What's new in 2.3

2.3 fixes two `sp_whowasactive` problems and changes some output:

- **Procedures named like `sp_set_session_context` are no longer hidden.** 2.2 hid any
  command starting `EXEC sp_set_session_context`, so `sp_set_session_context_custom` and
  similar procedures disappeared too. Now only the call Fabric clients send when they
  connect is hidden: `EXEC`, the plain name, then anything that can't continue the name.
  Calls typed by hand as `EXECUTE`, `sys.sp_set_session_context` or
  `[sp_set_session_context]` are shown, because recognising every spelling made each call
  up to 50 times slower. `@show_system_spids = 1` still shows them all.
- **Long labels and blocker lists are kept whole.** Tables created by
  `sp_whowasactive @return_schema` now use `varchar(8000)` for `label` and `varchar(max)` for
  `blocking_session_ids`, so long QueryInsights labels and large blocker lists are saved
  intact. Widen existing tables before logging such values:

  ```sql
  ALTER TABLE dbo.whowasactive_log ALTER COLUMN label varchar(8000) NULL;
  ALTER TABLE dbo.whowasactive_log ALTER COLUMN blocking_session_ids varchar(max) NULL;
  ```

  Use your `@destination_table` name, not the `sp_whoisactive` table passed as
  `@whoisactive_log`.

## What's new in 2.2

2.2 changes some output to match Adam's procedure or to remove surprises. Check any
code that reads these values:

- `sp_whoisactive`: `blocking_session_id` is `NULL`, not `0`, when a request isn't
  blocked, as in Adam's sp_WhoIsActive. Code that uses `blocking_session_id = 0` to
  mean "not blocked" must use `IS NULL` instead, or `COALESCE(blocking_session_id, 0) = 0`
  for logs that hold both. `blocking_session_id > 0` and `<> 0` still find blocked
  requests. Log tables can hold both values; see
  [Logging snapshots to a table](#logging-snapshots-to-a-table-21).
- `sp_whowasactive`: `blocking_session_ids` from `@whoisactive_log` now includes
  negative blocking codes (`-2` orphaned distributed transaction, `-3` deferred
  recovery transaction, `-4` latch owner unknown) instead of hiding them. A row
  logged as not blocked, `0` or `NULL`, still adds nothing.
- `sp_whowasactive @group_by_query = 1` leaves out statements without a `query_hash`.
  They used to be added up in one row of unrelated statements. QueryInsights rarely
  leaves `query_hash` empty: a test warehouse had none in 438,000 statements over
  30 days. The ungrouped result still lists them.
- `sp_whowasactive` hides client `sp_set_session_context` calls whatever the case of
  `EXEC` and after leading spaces, tabs and line breaks, so `exec sp_set_session_context ...`
  is hidden like `EXEC sp_set_session_context ...`. `@show_system_spids = 1` still shows them.

Columns and parameters are unchanged.

## What's new in 2.1

2.1 adds parameters familiar from Adam's sp_WhoIsActive, adapted for Fabric:

- `@filter` / `@not_filter` by session, program, database, login, or host, with wildcards ([details](#filters-and-sort-order-21))
- `@sort_order` ([details](#filters-and-sort-order-21))
- `@destination_table`, `@return_schema` and `@schema`, to log snapshots to a table ([details](#logging-snapshots-to-a-table-21))
- `@get_outer_command`, which fills a new `sql_command` column, and `@get_full_inner_text` ([details](#outer-command-and-full-text-21))
- `@show_own_spid`, `@show_system_spids`, and `@help`
- a new companion procedure, [`sp_whowasactive`](#sp_whowasactive-query-history-21), for
  statements that have finished, from QueryInsights history, in a similar layout

Calls written for 2.0 work unchanged: the new parameters come after the existing ones,
and `sql_command` is added as the last (31st) column.

Not available, because Fabric doesn't expose what they need: `@get_plans` (live plan
DMVs are unsupported), `@get_task_info` and `@get_memory_info` (`sys.dm_os_*` task and
memory DMVs are unsupported), and `@delta_interval` (CPU and I/O counters are `NULL`, so
there's nothing to compare). `@get_avg_time` isn't included; the approximate ETA uses
the same QueryInsights history. `@output_column_list` and `@format_output` aren't
implemented.

## Installation

Open `sp_whoisactive.sql` in a SQL editor connected to the intended Fabric Warehouse
database and execute the whole file. It creates or updates `dbo.sp_whoisactive`,
then runs it once with default parameters. Installation requires permission to
create or alter the procedure; monitoring requires access to the relevant DMVs.

For query history, install [`sp_whowasactive`](#sp_whowasactive-query-history-21) the
same way from `sp_whowasactive.sql`. It is optional and independent of
`sp_whoisactive`.

The installed version is in the procedure's header comment (`Version: ...`). To check it:

```sql
SELECT OBJECT_DEFINITION(OBJECT_ID('dbo.sp_whoisactive'));
```

> **Upgrading from an earlier version:** the procedure is now named in lower case,
> `dbo.sp_whoisactive`. Fabric Warehouse object names are case-sensitive by default
> (catalog collation `Latin1_General_100_BIN2_UTF8`), so the old `dbo.sp_WhoIsActive`
> would otherwise remain beside the new one. **The install script drops the old
> `dbo.sp_WhoIsActive`** after creating the new procedure. Update any callers, and
> re-grant any permissions you had on the old name.
>
> The drop only happens when the old name is a separate object. In a warehouse created
> with a case-insensitive collation, both names refer to the same procedure, which the
> script simply upgrades in place; nothing is dropped.

## Usage

```sql
-- Active requests and idle sessions with an open transaction.
EXEC dbo.sp_whoisactive;

-- Add the oldest visible session transaction and lock details.
EXEC dbo.sp_whoisactive @get_transaction_info = 1, @get_locks = 1;

-- Add transitive blocking counts and front-end session settings.
EXEC dbo.sp_whoisactive @find_block_leaders = 1, @get_additional_info = 1;

-- Active requests only, or all visible user sessions.
EXEC dbo.sp_whoisactive @show_sleeping_spids = 0;
EXEC dbo.sp_whoisactive @show_sleeping_spids = 2;

-- Skip the QueryInsights history lookup (no percent_complete / eta_time; faster under load).
EXEC dbo.sp_whoisactive @get_eta = 0;

-- Parameters and output columns, with descriptions.
EXEC dbo.sp_whoisactive @help = 1;

-- Only Power BI sessions, hiding one login; wildcards are case-insensitive.
EXEC dbo.sp_whoisactive @filter_type = 'program', @filter = '%Power BI%',
    @not_filter_type = 'login', @not_filter = 'etl@contoso.com';

-- One session; the longest-running first.
EXEC dbo.sp_whoisactive @filter = '72';
EXEC dbo.sp_whoisactive @sort_order = '[dd hh:mm:ss.mss] DESC';

-- Which procedure is running, and the whole batch rather than the current statement.
EXEC dbo.sp_whoisactive @get_outer_command = 1, @get_full_inner_text = 1;
```

`@show_sleeping_spids` defaults to `1`: sessions without an active request are included only when they have an open transaction. `0` excludes them and `2` includes all visible user sessions. System sessions (and the QueryInsights application) are excluded unless `@show_system_spids = 1`; the monitoring connection is excluded unless `@show_own_spid = 1`.

### Filters and sort order (2.1)

`@filter` keeps matching rows and `@not_filter` removes them; `@filter_type` and
`@not_filter_type` say what each matches: `session` (the default), `program`,
`database`, `login`, or `host`. Session filters take a session ID (`0` or empty means
all). The other types use `LIKE`, so `%` and `_` are wildcards, and match
case-insensitively. Both filters can be used together. Fabric currently leaves
`host_name` empty, so a `host` filter can't pick out a machine.

`@sort_order` is a comma-separated list of output columns, each optionally in
`[brackets]` and followed by `ASC` (the default) or `DESC`, for example
`'[blocked_session_count] DESC, [start_time]'`. Unknown or repeated columns are
rejected. Ties are broken by `session_id` and `request_id`. With no sort order, rows
are ordered by `start_time`, as before.

### Outer command and full text (2.1)

`@get_full_inner_text = 1` makes `sql_text` the whole batch or module definition
instead of the current statement.

`@get_outer_command = 1` fills `sql_command`. When a procedure (or another module) is
running, it shows `EXEC [schema].[name]`; for an ad hoc batch, it shows the whole
batch. Unlike the SQL Server version, it can't show the exact command the client sent,
including parameter values: Fabric doesn't support `sys.dm_exec_input_buffer`, denies
`DBCC INPUTBUFFER`, and reports the module's handle for the connection too. For nested
procedures, the innermost running module is named.

### Logging snapshots to a table (2.1)

Fabric Warehouse doesn't support `INSERT ... EXEC`, so to keep history, let the
procedure write the rows itself. First create the table, using the statement
`@return_schema` builds (Fabric types such as `varchar` and `datetime2(3)`):

```sql
DECLARE @schema varchar(max);
EXEC dbo.sp_whoisactive @return_schema = 1, @destination_table = 'dbo.whoisactive_log',
    @schema = @schema OUTPUT;
EXEC (@schema);   -- or PRINT/SELECT @schema to review it first
```

Then log a snapshot on each call, for example from a pipeline or notebook schedule.
With `@destination_table`, no result set is returned:

```sql
EXEC dbo.sp_whoisactive @destination_table = 'dbo.whoisactive_log',
    @get_locks = 1, @find_block_leaders = 1, @get_outer_command = 1;
```

The table name can have one, two, or three parts. Rows are inserted by column name,
so keep the 31 column names that `@return_schema` creates. Each call's rows share one
`collection_time`. `@return_schema = 1` collects nothing; without a table name the
statement says `<table_name>`. Logging needs `INSERT` permission on the table, as well as
the usual DMV access. A call with nothing to log (no matching rows) inserts nothing.

> **Log tables created with 2.1.0:** 2.1.1 widens `login_name`, `host_name`,
> `database_name` and `program_name` from `varchar(128)` to `varchar(512)`. In a UTF-8
> warehouse, `varchar(128)` holds 128 bytes rather than 128 characters, so a long name
> with accented or other non-ASCII characters could make logging fail (error 2628).
> Fabric can widen an existing table in place:
>
> ```sql
> ALTER TABLE dbo.whoisactive_log ALTER COLUMN login_name varchar(512) NULL;
> ALTER TABLE dbo.whoisactive_log ALTER COLUMN host_name varchar(512) NULL;
> ALTER TABLE dbo.whoisactive_log ALTER COLUMN database_name varchar(512) NULL;
> ALTER TABLE dbo.whoisactive_log ALTER COLUMN program_name varchar(512) NULL;
> ```
>
> Tables created by `sp_whowasactive @return_schema` change the same way, from
> `varchar(256)`, for `login_name`, `database_name` and `program_name`.

The log grows with every call, so remove old rows on a schedule, for example
`DELETE FROM dbo.whoisactive_log WHERE collection_time < DATEADD(day, -30, GETDATE());`.
To review it, query it like any table:

```sql
-- Requests that ran for more than 10 minutes, or were blocked, in the last day.
SELECT collection_time, session_id, [dd hh:mm:ss.mss], blocking_session_id,
    login_name, program_name, sql_command, sql_text
FROM dbo.whoisactive_log
WHERE collection_time > DATEADD(day, -1, GETDATE())
    AND (blocking_session_id <> 0 OR [dd hh:mm:ss.mss] >= '00 00:10:00.000')
    AND request_id IS NOT NULL
ORDER BY collection_time, session_id;
```

Rows logged before 2.2 have `blocking_session_id = 0` for a request that wasn't
blocked; from 2.2 it is `NULL`. `blocking_session_id <> 0` finds blocked rows in both,
including the negative blocking codes, and `sp_whowasactive` reads both the same way.

### Performance

A default call took about 100 ms on an idle test warehouse, of which the generated
monitoring query is about 70 ms. While a large query was running it took about 700 ms,
almost all of it the QueryInsights ETA lookup; `@get_eta = 0` brings that back to about
100 ms. Filters, sort order, and the outer command add little; logging to a table took
about 225 ms. 2.1 is about 10 ms slower per call than 2.0.1: Fabric's cost per call grows
with the procedure's size, even for code that doesn't run, so 2.1 keeps its rarely used
options out of the main path.

For active requests, `dd hh:mm:ss.mss` and `start_time` describe the whole request.
`sql_text` shows the current statement when usable offsets are available; otherwise
it returns the available batch text. For a batch or loop, elapsed time is not the
duration of that individual statement or distributed execution.

For idle sessions, elapsed time is the time since the last request ended (or login if no request has ended), `start_time` is that idle-start time, and `sql_text` is the last batch when connection metadata is accessible. Request identifiers and request-only fields are `NULL`.

This procedure reports front-end sessions, transactions, locks, and blocking, not
distributed execution telemetry. The `CPU`, `reads`, `writes`, and
`physical_reads` columns are kept as typed `NULL` values rather than
misrepresenting front-end counters as distributed metrics. No memory or execution
row-count metrics are collected. Distributed execution metrics must be obtained
separately through QueryInsights, whose ingestion can lag by about 15 minutes.

In testing on a Fabric Warehouse, `sys.dm_exec_requests.cpu_time` (and the session-level
`cpu_time`) returned `-1` for every sample, for both distributed queries and a CPU-bound
front-end `WHILE` loop. `logical_reads`/`reads` stayed flat during each query and fell
when the work increased 5.5x (958 → 321 logical reads), while QueryInsights recorded
1,850 ms and 19,288 ms of allocated CPU for the same two queries. These counters do
not describe query cost or progress on Fabric.

To tell what an active request is doing, use `status` and `wait_info` instead:
`running` with no wait is front-end work (procedural T-SQL, compilation);
`EDC_EXEC` means the request is executing in the distributed engine; `LCK_*` waits
with a `blocking_session_id` mean the request is blocked.

### Approximate ETA (`percent_complete`, `eta_time`)

> **Warning: these values are estimates, not measurements, and are often inaccurate.**
> They compare the request's elapsed time with the elapsed time of the most recent
> successful execution of the same `query_hash` in QueryInsights. They do not measure
> completed work.

With `@get_eta = 1` (the default), the procedure looks up QueryInsights history for the
active requests' query hashes and returns:

- `percent_complete`: the engine's own `percent_complete` when it reports one
  (between 0 and 100); otherwise elapsed time as a percentage of the last successful
  run's duration. It is `NULL` when there is no usable history (no successful run in
  the last 14 days, a run under 100 ms, or a request in another database) and when
  the request has already run longer than the historical duration, so it never
  exceeds 100.
- `eta_time`: `start_time` plus the last successful run's duration. **An `eta_time`
  earlier than `collection_time` means the request has already run longer than its last
  successful execution**: a useful hint that it may be stalled, blocked, or processing
  more data than usual.

Known reasons the estimate can be wrong:

- Data volume, contention, capacity, caching, and parameter values change run time.
- `query_hash` identifies the current statement; in a multi-statement batch or loop,
  the request's elapsed time covers more than that statement.
- QueryInsights ingestion lags by about 15 minutes, so very recent runs are not used,
  and only runs from the last 14 days are searched.
- Only the current database's QueryInsights history is searched; requests in other
  databases get `NULL`.

The lookup is best-effort: if QueryInsights cannot be read (permissions, availability,
or any error), the ETA columns are `NULL` and the rest of the output is unaffected.
It costs one QueryInsights query per call when requests are active (about 35 ms idle and
about 375 ms extra while a large query was running in testing); use `@get_eta = 0` to
skip it.

`status` reports the request state, or the session state when there is no active
request. `open_tran_count` is the session's open transaction count. With
`@get_transaction_info = 1`, `tran_start_time` describes the oldest visible session
transaction, which need not be the active request's transaction when several exist.
This can include an engine autocommit transaction even when the session's open
transaction count is zero. If no mapped transaction is visible, or transaction
collection is disabled, `tran_start_time` is `NULL`. Unlike the SQL Server
version, this is the transaction begin time, not the time of its first transaction
log write.

With `@get_transaction_info = 1`, `implicit_tran` is `ON` if any
visible session transaction is a read-write `implicit_transaction`, `OFF` if
visible read-write transactions are explicit, and `NULL` if none is visible.
It is `NULL` when collection is disabled. Identification covers all mapped
transactions, even when the implicit transaction is not the oldest one.

With `@find_block_leaders = 1`, `blocked_session_count` counts distinct sessions
blocked directly or indirectly, using one snapshot of visible request blocking
edges. Duplicate requests do not inflate counts, cycles terminate without
counting the root itself, and nonpositive blocker IDs are excluded. Descendants
can be counted even when they are filtered out of the displayed rows. No
descendants produces `0`; disabled collection produces `NULL`. This is a
best-effort snapshot, not an atomic view of the later session/lock reads.
The collector uses indexed, session-local frontier tables, scoped to the call.
Each discovered root/descendant pair is expanded once; the number of pairs can
still grow quadratically on long chains, so collection remains opt-in.

With `@get_additional_info = 1`, `additional_info` is JSON (the SQL Server version uses XML).
It includes front-end session settings: `text_size`, `language`, `date_format`,
`date_first`, the ANSI/arithabort/quoted-identifier flags,
`transaction_isolation_level`, `lock_timeout`, and `deadlock_priority`.
`command_type` identifies the active front-end request command and is JSON `null`
for idle sessions. Execution `row_count`, memory, distributed metrics, SQL Agent
details, connection subnodes, and task-level block details are not included.
Disabled collection produces SQL `NULL`.

With `@get_locks = 1`, `locks` summarizes `sys.dm_tran_locks` by session. `locks` is
structured JSON, grouped by database, object, and lock like the SQL Server
version's XML. Database-level locks appear in each
database's `locks` array; other resources appear in `objects[].locks`. Equivalent
resource/subtype/mode/status entries are grouped with a numeric `request_count`.
Nonempty subtypes qualify `resource_type` as `type.subtype`.
Resource IDs are decimal JSON strings so 64-bit identifiers survive JavaScript
parsing without rounding; database/object IDs and counts remain numbers.

```json
{
  "databases": [{
    "database_id": 27,
    "database_name": "ExampleWarehouse",
    "locks": [],
    "objects": [{
      "object_id": 12345,
      "locks": [{
        "resource_type": "OBJECT",
        "resource_id": "12345",
        "resource_description": null,
        "request_mode": "IX",
        "request_status": "GRANT",
        "request_count": 1
      }]
    }]
  }]
}
```

Object locks include `object_id`, not a catalog name lookup that could itself wait behind DDL. Other databases' IDs must be resolved in their own database context. Resources that cannot be mapped to an object have `object_id: null` and retain their resource type, ID, and description. No locks produces `{"databases":[]}`; disabled collection produces SQL `NULL`. The DMV can omit waiting locks for a blocked distributed operation: use `blocking_session_id` as well, rather than assuming no `WAIT` entry means no blocking.

Transaction and lock collection are off by default; `tran_start_time` and `locks` are then `NULL`. Visibility follows the caller's DMV permissions. Reading connection metadata can require higher permissions; if it is unavailable, idle sessions remain visible with `sql_text = NULL`. Explicit transaction/lock collection requires permission to read the corresponding DMVs.

The optional reads (the QueryInsights ETA lookup and the connection-metadata probe)
catch their own errors. Calling the procedure inside your own transaction is safe:
Fabric Warehouse does not support `SET XACT_ABORT`, and in testing a caught error
left the caller's transaction open and usable.

**Fabric identifier extensions:** `query_hash`, `query_plan_hash`, `label`, and
`dist_statement_id` come directly from active request metadata. They are `NULL`
for idle sessions. `label` is the native request label; it is not parsed from SQL
text. The distributed statement ID identifies an execution but does not measure
distributed performance. None of these fields requires QueryInsights.

**Output columns:** the result always has the same 31 columns in a fixed order
(2.0 had 30; 2.1 appends `sql_command`, so existing column positions are unchanged).
Optional columns are present and `NULL` when their option is off; locks and session
settings are returned as JSON. `@help = 1` describes every column. For the column
changes from V1, see the
[v2.0.0 release notes](https://github.com/ProdataSQL/FabricWhoIsActive/releases/tag/v2.0.0).

Other sources investigated on a Fabric daily endpoint:
- `sys.dm_tran_database_transactions` is queryable, but its log counters were zero in the read-only probe; log metrics are not included in this procedure.
- `sys.dm_exec_query_stats` returns cached-query metrics, but had no matching entry for the running distributed sample batch. It is not a verified source of distributed query CPU or progress.
- `queryinsights.sql_pool_insights` returns historical pool utilization and pressure. `queryinsights.active_long_running_queries` was queryable but returned no rows during the probes, including while the sample loop was active.

These observations apply to the tested daily endpoint and permissions; availability and metric coverage must be checked on other deployments.

Limitations:
- Live query-plan retrieval through `sys.dm_exec_query_plan`, `sys.dm_exec_text_query_plan`, and `sys.dm_exec_query_statistics_xml` was not supported on the tested endpoint. This does not rule out estimated plans through `SHOWPLAN_XML`.
- Wait stats are pretty generic
- Distributed CPU, I/O, and memory metrics are not reported; progress is only the approximate history-based ETA.
- No XML or ring buffer support in Fabric
- The following sources returned unsupported errors on the tested Fabric Warehouse daily endpoint:
  - sys.dm_os_sys_info
  - sys.dm_os_workers
  - sys.dm_os_threads
  - sys.dm_os_waiting_tasks
  - sys.dm_db_task_space_usage
  - sys.dm_exec_query_statistics_xml
  - sys.dm_exec_text_query_plan
  - sys.dm_broker_activated_tasks
  - sys.dm_os_tasks
  - sys.dm_db_session_space_usage

## sp_whowasactive: query history (2.1)

`sp_whoisactive` shows what is running now. `sp_whowasactive` shows what has already
run: finished statements from the warehouse's QueryInsights history
(`queryinsights.exec_requests_history`), with the same conventions for filters, sort
order, logging and help. Where a column means the same thing, it has the same name as
in `sp_whoisactive`, such as `dd hh:mm:ss.mss`, `session_id`, `sql_text`,
`query_hash` and `dist_statement_id`. The [screenshot at the top](#fabric-whoisactive)
shows a typical result.

```sql
-- What ran in the last hour.
EXEC dbo.sp_whowasactive;

-- What was running at 02:15 last night?
EXEC dbo.sp_whowasactive @at_time = '2026-12-11 02:15';

-- The overnight window: pipeline statements over a minute, longest first.
EXEC dbo.sp_whowasactive @start_time = '2026-12-10 22:00', @end_time = '2026-12-11 06:00',
    @filter_type = 'program', @filter = 'Data Integration%', @min_duration_ms = 60000,
    @sort_order = '[dd hh:mm:ss.mss] DESC';

-- What failed in the last day?
EXEC dbo.sp_whowasactive @minutes = 1440, @status = 'Failed';

-- Heaviest queries this week, one row per query_hash.
EXEC dbo.sp_whowasactive @minutes = 10080, @group_by_query = 1, @sort_order = '[CPU] DESC';

-- Which procedure call (with its parameters) ran each statement of a labelled job?
EXEC dbo.sp_whowasactive @filter_type = 'label', @filter = 'nightly%', @get_outer_command = 1;
```

Install it the same way as `sp_whoisactive`: run `sp_whowasactive.sql` in the
warehouse. Reading QueryInsights requires Contributor or higher on the workspace.
`EXEC dbo.sp_whowasactive @help = 1` lists every parameter and column.

**Default window.** The last 60 minutes, including any statement that overlapped
them: a load that started two hours ago and finished 30 minutes ago is included.
Rows are newest first, up to 1,000 (`@top`). `@minutes`, `@start_time` /
`@end_time`, or `@at_time` (one moment) change the window. Statements that started
more than a day before the window are not included, which keeps the scan short.
All times, in the parameters and the output, are UTC, as in QueryInsights: 02:15
Irish summer time is 01:15 UTC.

**Hidden by default:**
- Procedural statements that took under a second: assignments, `IF`, `TRY`/`CATCH`,
  `SET` and `PRINT`. Each line of a procedure is its own row in history, so a loop
  would otherwise fill the result. `@show_procedural = 1` shows them.
- QueryInsights' own queries and the `sp_set_session_context` calls Fabric clients
  make when they connect, whatever the case of `EXEC` and any leading whitespace.
  `@show_system_spids = 1` shows them.

**Parameters:**

| Parameter | Default | Purpose |
|---|---|---|
| `@minutes` | `60` | Window length, counted back from `@end_time`; 1 to 43200 (30 days) |
| `@start_time`, `@end_time` | `NULL`, now | Explicit window (UTC); `@start_time` overrides `@minutes` |
| `@at_time` | `NULL` | Only statements running at that moment (UTC) |
| `@filter`, `@filter_type` | `''`, `'session'` | `session`, `program`, `database`, `login`, `label`, `query_hash`, `statement_id` or `command`; text types take `%` and `_` wildcards and ignore case |
| `@not_filter`, `@not_filter_type` | `''`, `'session'` | The same, to exclude |
| `@min_duration_ms` | `0` | Hide shorter statements |
| `@status` | `''` | `Succeeded`, `Failed`, `Canceled`, or `Logged` (see below) |
| `@show_system_spids`, `@show_procedural` | `0` | See above |
| `@group_by_query` | `0` | One row per `query_hash`: runs, failed and canceled runs, average, minimum, maximum and total duration, total CPU, data scanned, and the latest run's details. Statements without a `query_hash` are left out |
| `@get_resource_info` | `1` | CPU, data scanned, `row_count` and `result_cache_hit`; `0` returns them as `NULL`, also in the grouped totals |
| `@get_outer_command` | `0` | `sql_command` shows the procedure call that ran the statement, with its parameter values |
| `@get_session_info` | `0` | Session start time and settings. QueryInsights records a session only after it disconnects, so both `session_start_time` and `additional_info` are `NULL` for sessions still connected. |
| `@whoisactive_log` | `''` | A `sp_whoisactive` log table: adds blocking and waits captured live, and statements not in history yet (see below) |
| `@sort_order`, `@top` | `''`, `1000` | As in `sp_whoisactive` |
| `@destination_table`, `@return_schema`, `@schema`, `@help` | | As in `sp_whoisactive` |

**What history adds.** `CPU` holds real values here (QueryInsights' allocated CPU
time), unlike the always-`NULL` column in `sp_whoisactive`, along with data scanned
from remote storage, memory and disk, `row_count`, `status`, `error_code`, and
`queued_ms` (time between submission and start). `root_batch_id` groups the
statements of one batch or procedure call. `sql_command` shows the whole procedure
call with its parameters, which the live DMVs can't.

**What history can't show:**
- **Statements still running, or finished in the last few minutes.** QueryInsights
  can take up to 15 minutes to show a statement; in testing it took between 30
  seconds and 5 minutes. The `history_complete_until` column gives the latest
  `end_time` ingested, so a statement missing after that time may not have arrived
  yet. Use `sp_whoisactive` for anything current, or the log below to fill the gap.
- **Blocking, waits and locks.** QueryInsights doesn't record them.
- **Host name**, and anything older than QueryInsights keeps (30 days).

**Filling both gaps with the `sp_whoisactive` log.** If you
[log `sp_whoisactive` snapshots](#logging-snapshots-to-a-table-21), for example
every minute from a pipeline or notebook, pass the log table as `@whoisactive_log`:

- Rows are matched on `dist_statement_id` and gain `blocking_session_ids`,
  `wait_info`, `blocked_session_count` and the number of `logged_snapshots`.
  `blocking_session_ids` lists every blocker the log saw, including negative blocking
  codes such as `-4` (latch owner unknown); snapshots taken while the statement wasn't
  blocked add nothing.
- Statements the log saw that history doesn't have yet (still running, or finished
  but not ingested) are added with `status = 'Logged'`. Their duration runs from the
  request's start to the last snapshot, `end_time` is `NULL`, and the history-only
  columns (`CPU`, data scanned, `row_count`, `statement_type`) are `NULL`. Once
  QueryInsights ingests a statement, its `Logged` row is replaced by the history row,
  so each statement appears once. `@status = 'Logged'` shows only these rows. Only
  statements in the current warehouse are added: the log also sees other databases
  on the same endpoint, and their statements never reach this warehouse's history.

The log only catches statements that were running when a snapshot was taken, so
statements shorter than the logging interval can still be missing until QueryInsights
has them.

```sql
-- Everything over a minute in the last day, including what history doesn't have yet.
EXEC dbo.sp_whowasactive @minutes = 1440, @min_duration_ms = 60000,
    @whoisactive_log = 'dbo.whoisactive_log';
```

**Performance.** On a test warehouse, a default call took about 700 ms and returned
1,000 rows. About 400 ms of that is the `history_complete_until` lookup, which is
skipped for windows that ended over an hour ago. Grouping a week of history took
about 1.5 s. `@get_outer_command` looks up each statement's batch, so it is slower:
about 2 s for 50 rows.

## Using with AI agents

AI assistants and agents (Copilot, Claude and others) are increasingly used to watch
and troubleshoot workloads. `sp_whoisactive` gives an agent one call that answers
"what is happening on this warehouse right now?", which QueryInsights and the
workspace monitoring Eventhouse can't: both are history and lag behind.

**Why it suits agents:**
- **One call, one result set,** always the same 31 columns in the same order. There's
  no need for the agent to work out DMV joins, statement offsets or blocking chains.
  `@help = 1` describes every parameter and column, so an agent can discover them.
- **Narrow and sort in the call:** `@filter`, `@not_filter` and `@sort_order` keep
  results small.
- **Structured details:** locks, session settings and other details are JSON, which
  agents can parse.
- **Safe to run often:** it only reads, catches its own optional-read errors, and is
  safe inside a transaction.

**How to call it:** use any tool that can run T-SQL against the Warehouse SQL
endpoint, such as a SQL or Fabric MCP server, or a Python script with `pyodbc`. Give
the agent a read-only identity that can see the DMVs; it doesn't need permission to
create or alter objects.

```sql
-- What's running, and is anything stuck?
EXEC dbo.sp_whoisactive;

-- Investigating blocking.
EXEC dbo.sp_whoisactive @find_block_leaders = 1, @get_locks = 1, @get_transaction_info = 1;

-- Everything, including idle sessions.
EXEC dbo.sp_whoisactive @show_sleeping_spids = 2;
```

**Guidance to give the agent**, for example in its instructions or a skill:

> - `status = running` with `wait_info` starting `EDC_EXEC` means the query is
>   executing in the distributed engine. This is normal for long queries.
> - `blocking_session_id` set (it is NULL when not blocked), or `LCK_*` waits, means the request is blocked. Report
>   the blocker's `session_id`, `login_name`, `sql_text` and `open_tran_count`. A
>   sleeping blocker with an open transaction is a common cause.
> - `eta_time` earlier than `collection_time` means the request has already run longer
>   than its last successful run, so it may be stalled. `percent_complete` is an
>   estimate, not a measurement; say so when you report it.
> - `CPU`, `reads`, `writes` and `physical_reads` are always NULL on Fabric. Don't
>   treat NULL as zero.
> - For history (how long a query usually takes, what failed earlier, what was
>   running at a given time, trends), call `sp_whowasactive`, which reads
>   QueryInsights and can lag by up to 15 minutes; check `history_complete_until`
>   before saying something didn't run. Use the workspace monitoring Eventhouse for
>   other Fabric items. Join with `query_hash` or `dist_statement_id`.
> - Don't kill sessions or change anything without asking the user first.

**Typical prompts:**
- *"Is anything blocked on my warehouse right now? Who is the head blocker?"*
- *"The nightly load seems slow. Is it stalled or just busy?"*
- *"Check every 5 minutes for 30 minutes and tell me if any query goes past its ETA."*

## Testing utility

`test\Test-WhoIsActive.ps1` is an optional PowerShell utility for integration testing,
not part of normal procedure usage. It checks session visibility, transaction
diagnostics, JSON locks, and real blocking using three reusable Entra-authenticated
ODBC connections.

Requires PowerShell 7, `Microsoft.PowerShell.ThreadJob`, a Microsoft ODBC SQL Server
driver, DMV access, and `VIEW DEFINITION` permission.

```powershell
.\test\Test-WhoIsActive.ps1 `
    -Server '<SQL-endpoint>' -Database '<database>' -User '<Entra-user>' -Deploy
```

The default sign-in opens a Microsoft sign-in window through the ODBC driver. To
reuse your Azure CLI sign-in instead (no window), run `az login` first and pass
`-UseAzLogin`, adding `-TenantId` when the warehouse is in a tenant other than the
CLI's default account. This mode connects with SqlClient and needs no ODBC driver:

```powershell
.\test\Test-WhoIsActive.ps1 `
    -Server '<SQL-endpoint>' -Database '<database>' -UseAzLogin -TenantId '<tenant-id>' -Deploy
```

`-Deploy` requires permission to create or alter the procedure and installs the
local SQL first. Omit it to test an existing installation; its definition must
match the local source.

**Run only in a test database.** The utility creates, alters, and drops its own
`dbo.WhoIsActive_Test_*` and `dbo.WhoIsActive_Log_*` tables, requiring the corresponding permissions. It rolls
back test transactions and closes connections without modifying existing workload
tables or sessions. An unconfirmed CREATE is reported rather than automatically
cleaned up. The script includes comment-based help; detailed coverage, synthetic
fixtures, failure handling, and validation gaps are recorded in the accompanying
commit description.

`test\Test-WhoWasActive.ps1` tests `sp_whowasactive` the same way and takes the same
parameters. It runs a small labelled workload, including a statement blocked while
`sp_whoisactive` logs it, then waits for QueryInsights to show it (up to
`-HistoryTimeoutMinutes`, default 20), so a run usually takes 2 to 15 minutes. It
needs Contributor or higher on the workspace and `dbo.sp_whoisactive` installed, and
drops its own `dbo.WhoWasActive_*` objects afterwards.

`test\Test-CleanupGuards.ps1` needs no database. It runs `Test-WhoWasActive.ps1`'s
cleanup block with failures injected, and checks that the original test failure is
still the one reported and that the remaining cleanup still runs.

## Sample workload

`samples\SampleDW-workload.sql` is a user-provided, read-only workload for the
existing SampleDW tables. It runs an **infinite loop** and must be cancelled
manually. Run it only in a test Warehouse, where ongoing query execution and
capacity consumption are acceptable. The testing utility does not start it.

Sample call below showing a long running query causing blocking
![image](https://github.com/ProdataSQL/FabricWhoIsActive/assets/19823837/9aaed6f8-8940-41be-995e-371bf3ab8d7b)


