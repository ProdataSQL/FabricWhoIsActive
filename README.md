# Fabric WhoIsActive
Fabric sp_WhoIsActive for real time SQL Monitoring
Monitoring TSQL Script for Fabric DW with similar output to https://whoisactive.com/ which is created and maintained by fellow MCM 
<a href="https://github.com/amachanic">Adam Machanic</a>, - probably the most widely used and known 3rd Party scripot for SqlDbEngine

If you haven't installed sp_WhoIsActive on all your SqlDbEngine, then its a must install. Adam's code is a master class in 
design, TSQL coding and extensibility. A lesson in how to go from a basic script to a swiss army knife for instant performance and monitoring ;-)

This Fabric DW script just shows exec requests, sessions and SQL Statements. When coming from SqlDbEngine this adds some familiarity to monitoring.

Maybe in the future we will use KQL and Log Analytics, but hopefully we get more DMVs to expand this type of solution.

Features:
- long runing queries
- view query text
- blocking session IDs, including sleeping sessions with open transactions
- optional counts of directly and indirectly blocked sessions
- front-end wait information
- optional transaction start times and lock details
- optional implicit-transaction identification and session settings
- native query labels and statement identifiers
- approximate `percent_complete` and `eta_time` from QueryInsights history (see the warning below)

## V2 changes: column consolidation

V2 consolidates the output around Adam Machanic's column names and limits live
diagnostics to front-end sessions, transactions, locks, and blocking. It enables
missing Adam diagnostics, adapts XML output to JSON, and retains unavailable Adam
runtime columns as `NULL`. Bob's history-based ETA is kept as an approximate,
hardened estimate (`@get_eta`). Fabric identifier extensions expose `query_hash`,
`query_plan_hash`, `label`, and `dist_statement_id`.

See [V2 changes and rationale](V2-changes.md) for the grouped column changes,
compatibility notes, and the reasons behind each addition, removal, or adaptation.

## Installation

Open `sp_whoisactive.sql` in a SQL editor connected to the intended Fabric Warehouse
database and execute the whole file. It creates or updates `dbo.sp_whoisactive`,
then runs it once with default parameters. Installation requires permission to
create or alter the procedure; monitoring requires access to the relevant DMVs.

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
```

`@show_sleeping_spids` defaults to `1`: sessions without an active request are included only when they have an open transaction. `0` excludes them and `2` includes all visible user sessions. System sessions and the monitoring connection are excluded in all modes.

For active requests, `dd hh:mm:ss.mss` and `start_time` describe the whole request.
`sql_text` shows the current statement when usable offsets are available; otherwise
it returns the available batch text. For a batch or loop, elapsed time is not the
duration of that individual statement or distributed execution.

For idle sessions, elapsed time is the time since the last request ended (or login if no request has ended), `start_time` is that idle-start time, and `sql_text` is the last batch when connection metadata is accessible. Request identifiers and request-only fields are `NULL`.

This procedure reports front-end sessions, transactions, locks, and blocking, not
distributed execution telemetry. Adam's `CPU`, `reads`, `writes`, and
`physical_reads` columns are retained as typed `NULL` values rather than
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
collection is disabled, `tran_start_time` is `NULL`. Unlike Adam Machanic's
SQL Server implementation, this is the transaction begin time, not the time of its
first transaction log write.

With `@get_transaction_info = 1`, Adam's `implicit_tran` column is `ON` if any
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

With `@get_additional_info = 1`, `additional_info` is JSON rather than Adam's XML.
It includes front-end session settings: `text_size`, `language`, `date_format`,
`date_first`, the ANSI/arithabort/quoted-identifier flags,
`transaction_isolation_level`, `lock_timeout`, and `deadlock_priority`.
`command_type` identifies the active front-end request command and is JSON `null`
for idle sessions. Execution `row_count`, memory, distributed metrics, SQL Agent
details, connection subnodes, and task-level block details are not included.
Disabled collection produces SQL `NULL`.

With `@get_locks = 1`, `locks` summarizes `sys.dm_tran_locks` by session. `locks` is
structured JSON, following the database/object/lock grouping of Adam Machanic's XML
output rather than its exact XML schema. Database-level locks appear in each
database's `locks` array; other resources appear in `objects[].locks`. Equivalent
resource/subtype/mode/status entries are grouped with a numeric `request_count`.
Nonempty subtypes qualify `resource_type` as `type.subtype`, following Adam's naming.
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

**Compatibility:** the result preserves Bob Duffy's column names and relative order
(including `eta_time` after `percent_complete`), renames `cpu` to Adam's `CPU`, and appends Adam Machanic's `tran_start_time`,
`locks`, `implicit_tran`, `blocked_session_count`, and `additional_info` columns.
Optional columns always exist and are `NULL` when disabled. This is not Adam's
exact output schema: JSON replaces XML, numeric output is unformatted, and the
transaction timestamp has the semantics described above. Update consumers using
`INSERT ... EXEC` or positional column access. Default output also now includes
idle sessions with open transactions.

The result has 30 columns. The native `label` and `dist_statement_id` extensions
are appended after `additional_info`, preserving the positions of the existing
28 columns rather than inserting fields into the inherited output.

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
`dbo.WhoIsActive_Test_*` table, requiring the corresponding permissions. It rolls
back test transactions and closes connections without modifying existing workload
tables or sessions. An unconfirmed CREATE is reported rather than automatically
cleaned up. The script includes comment-based help; detailed coverage, synthetic
fixtures, failure handling, and validation gaps are recorded in the accompanying
commit description.

## Sample workload

`samples\SampleDW-workload.sql` is a user-provided, read-only workload for the
existing SampleDW tables. It runs an **infinite loop** and must be cancelled
manually. Run it only in a test Warehouse, where ongoing query execution and
capacity consumption are acceptable. The testing utility does not start it.

Sample call below showing a long running query causing blocking
![image](https://github.com/ProdataSQL/FabricWhoIsActive/assets/19823837/9aaed6f8-8940-41be-995e-371bf3ab8d7b)


