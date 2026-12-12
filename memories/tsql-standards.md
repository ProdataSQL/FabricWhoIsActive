---
name: tsql-standards
description: T-SQL standards for this repo on Fabric Warehouse, and the lessons behind them. Read before writing or reviewing T-SQL.
updated: 2026-12-12
---

# T-SQL standards for Fabric Warehouse

The team's standards for all T-SQL in this repo, taken from how `sp_whoisactive.sql` and
`sp_whowasactive.sql` are written and what we learned on Fabric Warehouse. Each says what to do, then why.
Fabric looks like SQL Server but isn't: it compiles differently, compares text case-sensitively, stores text
as UTF-8, and supports only part of the SQL Server feature set.

Testing and release standards are in [testing-and-releases.md](testing-and-releases.md); decisions are in
[decisions-log.md](decisions-log.md).

## 1. Procedure layout

- **One script per procedure,** run in any SQL editor: a header comment, `SET ANSI_NULLS ON` and
  `SET QUOTED_IDENTIFIER ON`, then `CREATE OR ALTER PROCEDURE [dbo].[name]`.
- **The header comment** gives the version (also in the first line, so both change together), credits, and
  why the code is unusual, such as why it uses dynamic SQL.
- **Start the body with `SET NOCOUNT ON`,** and declare the main variables in one `DECLARE` list near the
  top.
- **Parameters:** lower-case snake_case; flags are `bit` and may not be NULL; text parameters default to
  `''`, not NULL. New parameters go at the end (section 10).

## 2. Validation, errors and help

- **Validate every parameter in one `CASE` expression** that returns the first error message, then
  `THROW 50000, @error, 1`. Not a series of `IF` blocks, and not `RAISERROR`.
- **Convert user input with `TRY_CONVERT`** and reject what doesn't convert.
- **`@help = 1` returns compact JSON tables** (parameters, then columns) built with `OPENJSON` over a JSON
  literal, then `RETURN`s.

**Why:** Fabric compiles every statement in a procedure on each call, so each extra statement costs every
caller time. One expression is also easier to read.

## 3. Dynamic SQL for option paths

- **Build optional work as dynamic SQL, so it compiles only when used.** Fabric compiles every statement in
  a procedure on every call, including statements that don't run, but not text inside a string. Run an
  optional step with `IF @option = 1 EXEC sys.sp_executesql N'…'`, or add it to the main query with
  `CASE WHEN @option = 1 THEN N'…' ELSE N'CAST(NULL AS type)' END`, so an option that is off costs nothing
  and the output keeps its shape. Measured: a plain-SQL ETA block made every call about 10 ms slower
  (102 vs 92 ms).
- **Run statements that may hit a missing object through `sp_executesql`, inside `TRY/CATCH`.** In plain
  SQL a missing object (QueryInsights not available) is a compile error that escapes `CATCH`; through
  `sp_executesql` it is caught (error 208). Only missing-object errors were tested. A nested scope also
  drops its temp tables when it ends.
- **Never concatenate user values.** Pass them as `sp_executesql` parameters, with `OUTPUT` parameters for
  results.
- **Rebuild table names from `PARSENAME` parts with `QUOTENAME`.** A name can't be a parameter.
- **Start long dynamic SQL from `CONVERT(nvarchar(max),N'')`.** A string built only from literals and
  `nvarchar(n)` pieces is cut off at 4,000 characters, with no error.
- **Call `sys.sp_executesql`** with its schema, and **put comments outside the dynamic string**: text inside
  it is sent on every call.

## 4. Style

- Keywords in upper case; names in lower-case snake_case; short table aliases (`s`, `r`, `h`).
- Indent with tabs. Line endings are CRLF.
- `COALESCE`, not `ISNULL`. `CONVERT` for conversions; `CAST(NULL AS type)` for a typed NULL column.
- Pass data between DMVs and tables as JSON (`JSON_ARRAYAGG`, then `OPENJSON … WITH`); they can't be joined
  directly.
- **Comments explain why,** especially where Fabric forces an unusual choice: `/* */` for a block, `--` for
  a line.

## 5. Text: case, collation and size

- **Comparisons are case-sensitive** (`Latin1_General_100_BIN2_UTF8`). For a case-insensitive match, apply
  `COLLATE Latin1_General_100_CI_AS_KS_WS_SC_UTF8` to both sides.
- **Object names are case-sensitive too.** `dbo.sp_WhoIsActive` is a different object from
  `dbo.sp_whoisactive`.
- **Give text from different sources an explicit collation** before combining it in `CASE`, `STRING_AGG`
  or JSON. Mixed collations make these fail.
- **Size `varchar` in bytes, not characters.** One UTF-8 character can take 4 bytes, so a column that
  receives an `nvarchar(128)` name should be `varchar(512)`; too small gives error 2628.
- **A log table must hold anything the procedure can return.** Match the source width; use `max` for lists
  that can grow.
- **`STRING_AGG`'s result type follows its input type.** Convert the input to `varchar(max)` when the result
  can exceed 8,000 bytes.

## 6. Missing data

- **Missing data must not hide a row.** `<>` and `NOT LIKE` also drop NULLs, and `CROSS APPLY` drops rows
  with no match. Allow NULL explicitly, or use `NOT EXISTS` or `OUTER APPLY`.
- **When an option is off or data is unavailable, return SQL NULL** in every output mode. Not `0`, and not a
  JSON object full of nulls.

## 7. JSON on Fabric

Fabric has no XML type, so structured columns (`locks`, `additional_info`) are JSON text.

- **Use `JSON_OBJECT` and `JSON_ARRAYAGG`,** not hand-built `STRING_AGG` + `STRING_ESCAPE` JSON. They
  support `ORDER BY` and results over 8,000 characters, escape correctly, and timed the same in real calls.
  `JSON_ARRAYAGG` returns NULL for an empty set and skips NULL inputs.
- **Embed nested JSON with `JSON_QUERY`,** or it becomes a quoted string.
- **`OPENJSON … WITH` needs `AS JSON` for object columns,** or the column is NULL.
- **`FOR JSON PATH` fails as a subquery over warehouse tables** (error 15802). It works at top level and over
  DMVs.

## 8. Fabric behaviour to plan for

- **DMVs show requests from every database on the endpoint.** Filter on `DB_ID()` or `DB_NAME()`.
- **DMV CPU and read counters are meaningless** (`cpu_time` was -1 on every sample). Use `status` and
  `wait_info`: `EDC_EXEC` means the distributed engine is running the request; `LCK_*` with a
  `blocking_session_id` means blocked.
- **`GETDATE()` and QueryInsights times are UTC.** `sys.dm_exec_sessions.host_name` is always empty.
- **Missing features:** no input buffer (`sys.dm_exec_input_buffer`, `DBCC INPUTBUFFER`), no `INSERT … EXEC`,
  no recursive CTEs (on the tested endpoint), no `SET XACT_ABORT`, no `SQL_VARIANT_PROPERTY` (error 15871).
- **Some DMVs need more permission** (`sys.dm_exec_connections`). Check access and leave those details out
  rather than failing the call.

## 9. QueryInsights

- **History lags.** A session is recorded only after it disconnects, and a statement can take up to 15
  minutes to arrive. For running statements, use the DMVs.
- **Bound every scan on `start_time`,** so QueryInsights can skip old data.
- **Command text has each quote doubled.** Undo it before showing or comparing the text.
- **Command text has no leading whitespace,** so don't `LTRIM` it. Text from the `sp_whoisactive` log is raw
  DMV text and can, so a filter that also sees log rows keeps `LTRIM`.
- **Filter long text per row with a prefix `LIKE`; favour `LIKE` over `CROSS APPLY` parsing.** `command` can
  hold a whole procedure, and parsing or whole-string functions (`REPLACE`, `TRANSLATE`) read all of it on
  every row. On Dev, `CROSS APPLY` parsing of `command` made the default `sp_whowasactive` call 322%
  slower and added about 72 seconds over 30 days of history. `CROSS APPLY` on a small input, such as
  parsing `@sort_order` once per call, is fine.
- **Estimates from history are hints, not measurements.** Any QueryInsights error leaves the ETA NULL rather
  than failing the call.

## 10. Output contract

- **A fixed set of columns in a fixed order,** with Adam Machanic's names where Fabric can supply them.
  Optional columns stay in the result and are NULL when off.
- **Add new columns and parameters at the end,** so positional calls and existing log tables keep working.
- **Report what the front end can see:** sessions, transactions, locks and blocking. Distributed execution
  metrics come from QueryInsights.
- **`blocking_session_id` is NULL when not blocked** (from 2.2.0). In log queries use `<> 0`, `> 0` or
  `IS NULL`, never `= 0`, because older logs hold `0`.
- **Don't change the caller's state.** Change session options only inside a nested scope. The procedures
  must be safe to call inside a caller's transaction.

## 11. Simple code for real cases

- **A filter is one predicate a reviewer can describe in one sentence.** If you disagree about readability,
  compare tokens, nesting depth and nested query blocks rather than arguing.
- **Handle the cases that occur, and fail open on the rest.** Count a case in real data before handling it.
  If handling a case nobody has seen costs every call time, leave it out and fix it when someone reports
  it; showing an extra row is better than slowing every call.

## 12. Performance gate

Weigh a feature's value against what it costs every call. Benchmark against a baseline only when a change
can change how much work a call does.

- **When it's required:** new or changed per-row predicates, joins, `APPLY` or subqueries over
  QueryInsights or the DMVs; functions on long text columns such as `command` or `sql_text`; new
  aggregations, window functions or extra passes over history; anything that changes the shape of the
  dynamic SQL. **Not required** for comments, help text, renames, version or header changes, test-only
  changes, or optional paths that are off by default (still say what they cost in the PR).
- **How to measure:** install `main` and the candidate side by side under temporary names. Make one warm-up
  call each, then alternate calls over the same fixed window and compare medians: at least 11 calls at the
  default window, and for `sp_whowasactive` at least 5 each at 1 day and 7 days. Hash both outputs to check
  they return the same rows. Drop the temporary procedures, and put the table in the PR description.
- **The budget:** a regression above 10% or 100 ms on the default call, or 25% on longer windows, needs a
  written justification in the PR that weighs it against how often the case occurs in 30 days of real
  QueryInsights data. If it never occurs, prefer the cheaper design (section 11).
