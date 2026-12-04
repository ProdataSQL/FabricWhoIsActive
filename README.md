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
- reads and writes
- blocking session IDs, including sleeping sessions with open transactions
- some wait stat info
- shows engine-reported `percent_complete`
- includes `dist_statement_id` for correlation with QueryInsights `distributed_statement_id`
- optional transaction start times and lock details

## Installation

Open `sp_WhoIsActive.sql` in a SQL editor connected to the intended Fabric Warehouse
database and execute the whole file. It creates or updates `dbo.sp_WhoIsActive`,
then runs it once with default parameters. Installation requires permission to
create or alter the procedure; monitoring requires access to the relevant DMVs.

## Usage

```sql
-- Active requests and idle sessions with an open transaction.
EXEC dbo.sp_WhoIsActive;

-- Add the oldest visible session transaction and lock details.
EXEC dbo.sp_WhoIsActive @get_transaction_info = 1, @get_locks = 1;

-- Active requests only, or all visible user sessions.
EXEC dbo.sp_WhoIsActive @show_sleeping_spids = 0;
EXEC dbo.sp_WhoIsActive @show_sleeping_spids = 2;
```

`@show_sleeping_spids` defaults to `1`: sessions without an active request are included only when they have an open transaction. `0` excludes them and `2` includes all visible user sessions. System sessions and the monitoring connection are excluded in all modes.

For active requests, `dd hh:mm:ss.mss` and `start_time` describe the whole request.
`sql_text` shows the current statement when usable offsets are available; otherwise
it returns the available batch text. For a batch or loop, elapsed time is not the
duration of that individual statement. CPU and I/O values are request-level
counters and should not be assumed to represent the complete distributed workload.

For idle sessions, elapsed time is the time since the last request ended (or login if no request has ended), `start_time` is that idle-start time, and `sql_text` is the last batch when connection metadata is accessible. CPU and I/O values are session-lifetime counters. An unavailable CPU value of `-1` is returned as `NULL`. Request identifiers and request-only fields are `NULL`.

`session_status` always reports the session state. `open_tran_count` is the session's
open transaction count. With `@get_transaction_info = 1`, `transaction_id`,
`tran_start_time`, and `tran_elapsed_time_ms` all describe the same oldest visible
session transaction, which need not be the active request's transaction when several
exist. This can include an engine autocommit transaction even when the session's open
transaction count is zero. If no mapped transaction is visible, all three fields
are `NULL`, even if the request itself exposes a transaction ID. When transaction
collection is disabled, `transaction_id` reports the active request's transaction
and the transaction timing fields are `NULL`.

With `@get_locks = 1`, `lock_count` and `locks` summarize `sys.dm_tran_locks` by session. `locks` is structured JSON, following the database/object/lock grouping of Adam Machanic's XML output rather than its exact XML schema. Database-level locks appear in each database's `locks` array; other resources appear in `objects[].locks`. Equivalent resource/mode/status entries are grouped with a numeric `request_count`; the sum of those counts equals `lock_count`. Resource IDs are decimal JSON strings so 64-bit identifiers survive JavaScript parsing without rounding; database/object IDs and counts remain numbers.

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

Transaction and lock collection are off by default; transaction timing, `lock_count`, and `locks` are then `NULL`. Visibility follows the caller's DMV permissions. Reading connection metadata can require higher permissions; if it is unavailable, idle sessions remain visible with `sql_text = NULL`. Explicit transaction/lock collection requires permission to read the corresponding DMVs.

Call outside explicit caller transactions when connection-metadata permissions are
restricted. The permission probe's transaction-state effects with `XACT_ABORT`
under a lower-privileged Fabric identity have not been verified.

Historical estimates are disabled. The new `estimated_percent_complete` column
is a typed `NULL` (`decimal(9,2)`), and the existing `eta_time` column is a typed
`NULL` (`datetime`). `percent_complete` now reports only the engine value, without
the original historical-estimate fallback. Request elapsed time cannot safely be
compared with statement history to estimate progress. The procedure no longer
reads QueryInsights.

**Compatibility:** the result adds `estimated_percent_complete` before `eta_time`
and appends diagnostic columns. Update consumers using `INSERT ... EXEC` or
positional column access; the original result schema is not preserved. Default
output also now includes idle sessions with open transactions.

Other sources investigated on a Fabric daily endpoint:
- `sys.dm_tran_database_transactions` is queryable, but its log counters were zero in the read-only probe; log metrics are not included in this procedure.
- `sys.dm_exec_query_stats` returns cached-query metrics, but had no matching entry for the running distributed sample batch. It is not a verified source of distributed query CPU or progress.
- `queryinsights.sql_pool_insights` returns historical pool utilization and pressure. `queryinsights.active_long_running_queries` was queryable but returned no rows during the probes, including while the sample loop was active.

These observations apply to the tested daily endpoint and permissions; availability and metric coverage must be checked on other deployments.

Limitations:
- Live query-plan retrieval through `sys.dm_exec_query_plan`, `sys.dm_exec_text_query_plan`, and `sys.dm_exec_query_statistics_xml` was not supported on the tested endpoint. This does not rule out estimated plans through `SHOWPLAN_XML`.
- Wait stats are pretty generic
- CPU values can be unavailable or incomplete for distributed work.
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


