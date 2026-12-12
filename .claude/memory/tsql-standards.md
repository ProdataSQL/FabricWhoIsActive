---
name: tsql-standards
description: T-SQL standards for Fabric Warehouse in this repo, and what we learned building them. Read before writing or reviewing T-SQL.
updated: 2026-12-12
---

# T-SQL standards for Fabric Warehouse

These are the team's standards for T-SQL in this repo, and the lessons behind them. Each one was learned on
Fabric Warehouse while building versions 2.0 to 2.2. Each says what to do, then why.

If you are new to Fabric Warehouse: it looks like SQL Server, but it is not. It compiles differently,
compares text case-sensitively, stores text as UTF-8, and supports only part of the SQL Server feature set.
Most standards below come from one of those differences.

Testing and release standards are in [testing-and-releases.md](testing-and-releases.md). Team decisions are
in [decisions-log.md](decisions-log.md).

## 1. Keep procedures lean

- Validate parameters in one `CASE` expression, not a series of `IF` blocks.
- Return help (`@help = 1`) as compact JSON.
- Put optional or rarely used work in dynamic SQL, and run it with `sp_executesql` only when asked for.

**Why:** Fabric compiles every statement in a procedure on each call, including statements that don't run.
It does not compile text inside a string. Measured: a plain-SQL ETA block made each call about 10 ms slower
(102 ms vs 92 ms median).

## 2. Dynamic SQL

- **Run statements that may hit a missing object through `sp_executesql`, inside `TRY/CATCH`.** In plain
  SQL, a compile-time error such as a missing object (QueryInsights not available) escapes `CATCH`; through
  `sp_executesql` it is caught (error 208). Only missing-object errors were tested, so don't claim this for
  permission errors. A nested scope also drops its temp tables when it ends.
- **Never concatenate user values.** Pass them as `sp_executesql` parameters.
- **Rebuild table names from `PARSENAME` parts with `QUOTENAME`.** A name can't be a parameter, so this is
  the safe way to put it in the string.
- **Start long dynamic SQL from `CONVERT(nvarchar(max),N'')`.** A string built only from literals and
  `nvarchar(n)` pieces is cut off at 4,000 characters, with no error.
- **Put comments outside the dynamic string.** Text inside it is sent on every call.

## 3. Text: case, collation and size

- **Comparisons are case-sensitive.** Fabric and QueryInsights use `Latin1_General_100_BIN2_UTF8`. For a
  case-insensitive match, apply `COLLATE Latin1_General_100_CI_AS_KS_WS_SC_UTF8` to both sides.
- **Object names are case-sensitive too.** `SP_SET_SESSION_CONTEXT` fails, and `dbo.sp_WhoIsActive` is a
  different object from `dbo.sp_whoisactive`.
- **Give text from different sources an explicit collation** before combining it in `CASE`, `STRING_AGG`
  or JSON. Mixed collations make these fail.
- **Size `varchar` in bytes, not characters.** Text is UTF-8, and one character can take up to 4 bytes. A
  column that receives an `nvarchar(128)` name should be `varchar(512)`; too small gives error 2628.
  `ALTER TABLE … ALTER COLUMN` widens a column in place.
- **A log table must hold anything the procedure can return.** Match the source width, and use `max` for
  lists that can grow.
- **`STRING_AGG`'s result type follows its input type.** Convert the input to `varchar(max)` when the result
  can exceed 8,000 bytes.

## 4. Missing data

- **Missing data must not hide a row.** `<>` and `NOT LIKE` also drop rows where the value is NULL, and
  `CROSS APPLY` drops rows with no match. Allow NULL explicitly, or use `NOT EXISTS` or `OUTER APPLY`.
- **When an option is off or data is unavailable, return SQL NULL** in every output mode. Not `0`, and not a
  JSON object full of nulls.

## 5. JSON on Fabric

Fabric has no XML type, so structured columns (`locks`, `additional_info`) are JSON text.

- **`JSON_OBJECT` and `JSON_ARRAYAGG` work,** including `ORDER BY`, `RETURNING json`, and results over 8,000
  characters. `JSON_ARRAYAGG` returns NULL for an empty set and skips NULL inputs.
- **Embed nested JSON with `JSON_QUERY`.** Otherwise it becomes a quoted string, for example
  `CASE … THEN JSON_OBJECT(...) END` inside `JSON_ARRAYAGG`.
- **`OPENJSON … WITH` needs `AS JSON` for object columns,** or the column is NULL. This caused the 2.1.0 bug
  where logged `additional_info` was always NULL.
- **`FOR JSON PATH` fails as a subquery over warehouse tables** (error 15802). It works at top level and over
  DMVs.
- **Cost:** `JSON_OBJECT` is about 4 µs per object slower than hand-built `CONCAT` + `STRING_ESCAPE`, with no
  measurable difference in real calls. Whether to keep it is an open decision.

## 6. Fabric behaviour to plan for

- **DMVs show requests from every database on the endpoint.** Filter on `DB_ID()` or `DB_NAME()` where only
  this warehouse matters.
- **DMV CPU and read counters are meaningless.** `cpu_time` was -1 on every sample, and reads fell as work
  rose. Don't report them; use `status` and `wait_info` (`EDC_EXEC` means the distributed engine is running
  the request, `LCK_*` with a `blocking_session_id` means blocked).
- **`GETDATE()` and QueryInsights times are UTC.** `sys.dm_exec_sessions.host_name` is always empty.
- **Missing features:** no input buffer (`sys.dm_exec_input_buffer`, `DBCC INPUTBUFFER`), no `INSERT … EXEC`,
  no recursive CTEs (on the tested endpoint), no `SET XACT_ABORT`, no `SQL_VARIANT_PROPERTY` (error 15871).
  To log DMV rows to a table, build them as JSON in a variable and insert from `OPENJSON` in the same batch.
- **Some DMVs need more permission than others** (`sys.dm_exec_connections`). Check access and leave those
  details out, rather than failing the whole call.

## 7. QueryInsights

- **History lags.** A session is recorded only after it disconnects, and a statement can take up to 15
  minutes to arrive. For running statements, use the DMVs.
- **Command text has each quote doubled.** Undo it before showing or comparing the text.
- **Bound every scan on `start_time`,** so QueryInsights can skip old data.
- **Estimates from history are hints, not measurements.** The ETA compares elapsed time with a past run. Any
  QueryInsights error leaves it NULL rather than failing the call.

## 8. Output contract

- **A fixed set of columns in a fixed order,** with Adam Machanic's names where Fabric can supply them.
  Optional columns stay in the result and are NULL when off.
- **Add new columns and parameters at the end,** so positional calls and existing log tables keep working.
- **Report what the front end can see:** sessions, transactions, locks and blocking. Distributed execution
  metrics come from QueryInsights.
- **`blocking_session_id` is NULL when not blocked** (from 2.2.0). In log queries use `<> 0`, `> 0` or
  `IS NULL`, never `= 0`, because older logs hold `0`.
- **Don't change the caller's state.** Change session options only inside a nested scope. The procedures
  must be safe to call inside a caller's transaction.

## 9. Readability

- **Prefer a simple predicate** (`LIKE`, or a couple of `REPLACE`s) over a chain of `CROSS APPLY`s for
  filters. For housekeeping filters, failing open (showing a row you might have hidden) is acceptable.
  Simple code is easier to review, and an extra row does no harm.
- **Comments explain why,** especially where Fabric forces an unusual choice.
