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
- **Use `JSON_ARRAYAGG` and `JSON_OBJECT`, not hand-built `STRING_AGG` + `STRING_ESCAPE` JSON.** In bulk,
  `JSON_OBJECT` costs about 4 µs per object more, but in real calls the two timed the same, even under heavy
  locking (42,502 characters of lock JSON: 869 vs 873 ms), with byte-identical output. The built-in
  functions are simpler and escape correctly.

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
- **Command text has no leading whitespace.** QueryInsights strips it: none of 456,431 statements over 30
  days started with a space, tab or line break. Don't `LTRIM` it; that only adds cost. Text from the
  `sp_whoisactive` log is raw DMV text and can start with whitespace, so a filter that also sees log
  rows (`sp_whowasactive @whoisactive_log`) keeps `LTRIM`. On Dev it cost about 40 ms per 450,000 rows.
- **Bound every scan on `start_time`,** so QueryInsights can skip old data.
- **In per-row filters on long text such as `command`, use prefix `LIKE` patterns.** Avoid functions that
  process the whole string: `REPLACE`, `TRANSLATE`, `SUBSTRING`/`PATINDEX` chains, `CROSS APPLY` parsing.
  `command` can hold a whole procedure, and those functions read all of it on every row; a prefix `LIKE`
  reads only the start. Measured on Dev with `sp_whowasactive`'s housekeeping filter (PR #23), middle of
  11 calls:

  | Filter | 7-day window | 60-minute window |
  |--------|--------------|------------------|
  | One prefix `LIKE` | 1.6 s | 575 ms |
  | `REPLACE`/`TRANSLATE` normalising | 10.7 s | 770 ms |
  | `CROSS APPLY` + `PARSENAME` parsing | 75 s | 2,427 ms |

  The filter alone over 30 days (450,000 statements) showed the same order: 469 ms, 4.3 s and 73 s, against
  442 ms with no filter.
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

- **Favour `LIKE` over `CROSS APPLY` for filters.** A filter should be one expression a reviewer can
  describe in one sentence. Parsing text with `CROSS APPLY` is harder to read and far slower on Fabric.
  Measured on Dev with `sp_whowasactive`'s housekeeping filter:
  - Default 60-minute call: 575 ms with a prefix `LIKE`, 2,427 ms with `CROSS APPLY`, **a 322% increase**.
  - The filter alone over 30 days (about 450,000 statements): 0.47 s with a prefix `LIKE`, 73 s with
    `CROSS APPLY`, **about 72 seconds more**.
- **Measure readability, don't argue it.** In a review, compare tokens, nesting depth, nested query blocks
  and intermediate names (aliases the reader must track). These follow Halstead's size measures and
  SonarSource's Cognitive Complexity. For the housekeeping filter: one prefix `LIKE` is 2 lines, about 33
  tokens and no query blocks; PR #23's version is 10 lines, 166 tokens, 5 nested query blocks (`EXISTS`, a
  derived table, 3 `CROSS APPLY`s) and 8 intermediate names.
- **Handle the cases that really occur, and fail open on the rest.** Check real data before handling rare
  forms. In 30 days of Dev QueryInsights (456,431 statements), all 1,936 `sp_set_session_context` calls
  were sent as `EXEC sp_set_session_context`; the `sys.`, `EXECUTE` and bracketed spellings never
  occurred. For a housekeeping filter, showing a rare extra row does no harm.
- **Don't make every call pay for a theoretical case.** If handling a case nobody has seen costs time on
  every call, leave it out and fix it when someone reports it. PR #23's 18-case filter would have made
  every default `sp_whowasactive` call 322% slower (first bullet above) for spellings that never occurred.
- **Comments explain why,** especially where Fabric forces an unusual choice.

## 10. Performance gate

Weigh a feature's value against what it costs every call. Benchmark against a baseline only when a change
can change how much work a call does.

- **When it's required:** new or changed per-row predicates, joins, `APPLY` or subqueries over
  QueryInsights or the DMVs; functions on long text columns such as `command` or `sql_text`; new
  aggregations, window functions or extra passes over history; anything that changes the shape of the
  dynamic SQL. **Not required** for comments, help text, column renames, version or header changes,
  test-only changes, or optional paths that are off by default (still say what they cost in the PR).
- **How to measure:** install the baseline (`main`) and the candidate side by side under temporary
  names. Make one warm-up call each, then alternate calls over the same fixed window and compare
  medians: at least 11 calls at the default window, and for `sp_whowasactive` at least 5 each at 1 day
  and 7 days. Hash both outputs to check they return the same rows. Drop the temporary procedures
  afterwards, and put the table in the PR description.
- **The budget:** a regression above 10% or 100 ms on the default call, or above 25% on longer windows,
  needs a written justification in the PR. Weigh it against how often the case it handles occurs: count
  that in 30 days of real QueryInsights data. If the case never occurs, prefer the cheaper design and
  accept an extra row or failing open (section 9).
- **Why:** PR #23's `CROSS APPLY` + `PARSENAME` housekeeping filter made the default `sp_whowasactive`
  call 369% slower (639 ms to 3.0 s), and 1-day and 7-day calls took about 80 s instead of 1.0 to 1.7 s.
  It recognised spellings that occurred 0 times in 456,431 statements over 30 days. A single prefix
  `LIKE` timed the same as 2.2.0 and hid the same real rows. The PR reported only correctness tests,
  with no timings.
