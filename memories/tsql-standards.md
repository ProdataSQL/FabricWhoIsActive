---
name: tsql-standards
description: T-SQL standards for Fabric Warehouse in this repo, and what we learned building them. Read before writing or reviewing T-SQL.
updated: 2026-12-12
---

# T-SQL standards for Fabric Warehouse

The team's standards for T-SQL in this repo. Each says what to do, then why; each was learned on Fabric
Warehouse. Fabric looks like SQL Server but isn't: it compiles differently, compares text case-sensitively,
stores text as UTF-8, and supports only part of the SQL Server feature set. Most standards come from one of
those differences.

Testing and release standards are in [testing-and-releases.md](testing-and-releases.md); decisions are in
[decisions-log.md](decisions-log.md).

## 1. Keep procedures lean

- Validate parameters in one `CASE` expression, not a series of `IF` blocks.
- Return help (`@help = 1`) as compact JSON.
- Put optional or rarely used work in dynamic SQL, and run it with `sp_executesql` only when asked for.

**Why:** Fabric compiles every statement in a procedure on each call, including statements that don't run,
but not text inside a string. A plain-SQL ETA block made each call about 10 ms slower (102 vs 92 ms).

## 2. Dynamic SQL

- **Run statements that may hit a missing object through `sp_executesql`, inside `TRY/CATCH`.** In plain
  SQL, a missing object (QueryInsights not available) is a compile-time error that escapes `CATCH`; through
  `sp_executesql` it is caught (error 208). Only missing-object errors were tested. A nested scope also
  drops its temp tables when it ends.
- **Never concatenate user values.** Pass them as `sp_executesql` parameters.
- **Rebuild table names from `PARSENAME` parts with `QUOTENAME`.** A name can't be a parameter.
- **Start long dynamic SQL from `CONVERT(nvarchar(max),N'')`.** A string built only from literals and
  `nvarchar(n)` pieces is cut off at 4,000 characters, with no error.
- **Put comments outside the dynamic string.** Text inside it is sent on every call.

## 3. Text: case, collation and size

- **Comparisons are case-sensitive** (`Latin1_General_100_BIN2_UTF8`). For a case-insensitive match, apply
  `COLLATE Latin1_General_100_CI_AS_KS_WS_SC_UTF8` to both sides.
- **Object names are case-sensitive too.** `SP_SET_SESSION_CONTEXT` fails, and `dbo.sp_WhoIsActive` is a
  different object from `dbo.sp_whoisactive`.
- **Give text from different sources an explicit collation** before combining it in `CASE`, `STRING_AGG`
  or JSON. Mixed collations make these fail.
- **Size `varchar` in bytes, not characters.** One UTF-8 character can take 4 bytes, so a column that
  receives an `nvarchar(128)` name should be `varchar(512)`; too small gives error 2628.
  `ALTER TABLE … ALTER COLUMN` widens a column in place.
- **A log table must hold anything the procedure can return.** Match the source width; use `max` for lists
  that can grow.
- **`STRING_AGG`'s result type follows its input type.** Convert the input to `varchar(max)` when the result
  can exceed 8,000 bytes.

## 4. Missing data

- **Missing data must not hide a row.** `<>` and `NOT LIKE` also drop NULLs, and `CROSS APPLY` drops rows
  with no match. Allow NULL explicitly, or use `NOT EXISTS` or `OUTER APPLY`.
- **When an option is off or data is unavailable, return SQL NULL** in every output mode. Not `0`, and not a
  JSON object full of nulls.

## 5. JSON on Fabric

Fabric has no XML type, so structured columns (`locks`, `additional_info`) are JSON text.

- **Use `JSON_OBJECT` and `JSON_ARRAYAGG`, not hand-built `STRING_AGG` + `STRING_ESCAPE` JSON.** They support
  `ORDER BY`, `RETURNING json` and results over 8,000 characters, and escape correctly. In real calls they
  timed the same as hand-built JSON (869 vs 873 ms under heavy locking). `JSON_ARRAYAGG` returns NULL for
  an empty set and skips NULL inputs.
- **Embed nested JSON with `JSON_QUERY`,** or it becomes a quoted string (for example
  `CASE … THEN JSON_OBJECT(...) END` inside `JSON_ARRAYAGG`).
- **`OPENJSON … WITH` needs `AS JSON` for object columns,** or the column is NULL. This caused the 2.1.0 bug
  where logged `additional_info` was always NULL.
- **`FOR JSON PATH` fails as a subquery over warehouse tables** (error 15802). It works at top level and over
  DMVs.

## 6. Fabric behaviour to plan for

- **DMVs show requests from every database on the endpoint.** Filter on `DB_ID()` or `DB_NAME()`.
- **DMV CPU and read counters are meaningless.** `cpu_time` was -1 on every sample, and reads fell as work
  rose. Use `status` and `wait_info` instead: `EDC_EXEC` means the distributed engine is running the
  request; `LCK_*` with a `blocking_session_id` means blocked.
- **`GETDATE()` and QueryInsights times are UTC.** `sys.dm_exec_sessions.host_name` is always empty.
- **Missing features:** no input buffer (`sys.dm_exec_input_buffer`, `DBCC INPUTBUFFER`), no `INSERT … EXEC`,
  no recursive CTEs (on the tested endpoint), no `SET XACT_ABORT`, no `SQL_VARIANT_PROPERTY` (error 15871). To log DMV rows, build
  them as JSON in a variable and insert from `OPENJSON` in the same batch.
- **Some DMVs need more permission** (`sys.dm_exec_connections`). Check access and leave those details out
  rather than failing the call.

## 7. QueryInsights

- **History lags.** A session is recorded only after it disconnects, and a statement can take up to 15
  minutes to arrive. For running statements, use the DMVs.
- **Bound every scan on `start_time`,** so QueryInsights can skip old data.
- **Command text has each quote doubled.** Undo it before showing or comparing the text.
- **Command text has no leading whitespace** (0 of 456,431 statements in 30 days), so don't `LTRIM` it. Text
  from the `sp_whoisactive` log is raw DMV text and can start with whitespace, so a filter that also sees
  log rows (`sp_whowasactive @whoisactive_log`) keeps `LTRIM`; it costs about 40 ms per 450,000 rows.
- **Favour `LIKE` over `CROSS APPLY` for filters on long text such as `command`.** Use a prefix `LIKE`, not
  `CROSS APPLY` parsing or whole-string functions (`REPLACE`, `TRANSLATE`, `SUBSTRING`/`PATINDEX`).
  `command` can hold a whole procedure: those read all of it on every row, while a prefix `LIKE` reads only
  the start. Measured on Dev with `sp_whowasactive`'s housekeeping filter (PR #23):

  | Filter | Default 60-minute call | 7-day call | Filter alone, 30 days |
  |--------|------------------------|------------|-----------------------|
  | One prefix `LIKE` | 575 ms | 1.6 s | 0.47 s |
  | `REPLACE`/`TRANSLATE` | 770 ms | 10.7 s | 4.3 s |
  | `CROSS APPLY` + `PARSENAME` | 2,427 ms, **a 322% increase** | 75 s | 73 s, **about 72 seconds more** |

- **Estimates from history are hints, not measurements.** The ETA compares elapsed time with a past run; any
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

- **A filter is one predicate a reviewer can describe in one sentence** (see the `LIKE` rule in section 7).
- **Measure readability, don't argue it.** Compare tokens, nesting depth, nested query blocks and
  intermediate names, after Halstead's size measures and SonarSource's Cognitive Complexity. The
  housekeeping filter as one prefix `LIKE` is 2 lines, 33 tokens and no query blocks; PR #23's version was
  10 lines, 166 tokens, 5 nested query blocks and 8 intermediate names.
- **Handle the cases that occur, and fail open on the rest.** Count a case in real data before handling it.
  If handling a case nobody has seen costs time on every call, leave it out and fix it when someone
  reports it. All 1,936 `sp_set_session_context` calls in 30 days were `EXEC sp_set_session_context`; the
  `sys.`, `EXECUTE` and bracketed spellings PR #23 parsed for never occurred.
- **Comments explain why,** especially where Fabric forces an unusual choice.

## 10. Performance gate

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
  QueryInsights data. If it never occurs, prefer the cheaper design (section 9).
- **Why:** PR #23 reported only correctness tests. Its filter (section 7) made 1-day and 7-day calls take
  about 80 s instead of 1.0 to 1.7 s, for spellings that never occurred.
