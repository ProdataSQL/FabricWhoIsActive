# T-SQL standards for Fabric Warehouse

These are the team's rules for T-SQL in this repo. Each rule was checked on Fabric Warehouse during the
2.1.1 and 2.2.0 work. Each one says what to do, then why: a measurement, an error number, or an issue or PR.

If you are new to Fabric Warehouse: it looks like SQL Server, but it is not. It compiles differently,
compares text case-sensitively, stores text as UTF-8, and supports only part of the SQL Server feature set.
Most rules below come from one of those differences.

## 1. Compile cost

**Rule:** keep procedures lean.

- Validate parameters in one `CASE` expression, not a series of `IF` blocks.
- Return help (`@help = 1`) as compact JSON.
- Put optional work in dynamic SQL and run it with `sp_executesql` only when the caller asks for it.

**Why:** Fabric compiles every statement in a procedure on each call, including statements that don't run.
It does not compile text inside a string. So code that sits in the procedure costs time on every call,
even when it is skipped. Measured: a plain-SQL ETA block made each call about 10 ms slower
(102 ms vs 92 ms median).

## 2. Errors in dynamic SQL

**Rule:** run statements that may hit a missing object through `sp_executesql`, inside `TRY/CATCH`.

**Why:** in plain SQL inside `TRY/CATCH`, a compile-time error escapes `CATCH`. A missing object is a
compile-time error, for example when QueryInsights is not available. Run through `sp_executesql`, the same
error is caught (error 208). A nested scope also drops its temp tables when it ends.

**Limit:** only missing-object errors were tested. Don't claim this works for permission errors.

## 3. Dynamic SQL safety

- **Never concatenate user values into dynamic SQL.** Pass them as `sp_executesql` parameters.
  Why: concatenated values allow SQL injection and break on quotes.
- **Rebuild table names from `PARSENAME` parts with `QUOTENAME`.** For example, a log table name given as a
  parameter is split with `PARSENAME` and each part is wrapped in `QUOTENAME`.
  Why: a name can't be passed as a parameter, so this is the safe way to put it in the string.
- **Start long dynamic SQL from `CONVERT(nvarchar(max),N'')`.**
  Why: a string built only from literals and `nvarchar(n)` pieces is truncated at 4,000 characters, with no
  error. Starting from an `nvarchar(max)` value makes the whole result `nvarchar(max)`.
- **Put comments outside the dynamic string.**
  Why: text inside the string is sent to the engine on every call.

## 4. Collation

**Rule:** for a case-insensitive match, apply `COLLATE Latin1_General_100_CI_AS_KS_WS_SC_UTF8` to both sides
of the comparison.

**Why:** Fabric and QueryInsights compare text case-sensitively (`Latin1_General_100_BIN2_UTF8`).
So `'EXEC' = 'exec'` is false unless you add a CI collation.

**Also:** Fabric's catalog is case-sensitive. Object names must match their real case:
`SP_SET_SESSION_CONTEXT` in upper case fails, `sp_set_session_context` works.

## 5. UTF-8 sizing

**Rule:** size `varchar` columns in bytes, not characters. A column that receives an `nvarchar(128)` or
`nvarchar(256)` name should be `varchar(512)`.

**Why:** Fabric stores text as UTF-8. `varchar(n)` holds n bytes, and one character can take up to 4 bytes.
A 128-character name can need more than 128 bytes. Too small a column gives error 2628 (string truncated).
See issue #14, item R1.

**To fix an existing table:** `ALTER TABLE … ALTER COLUMN` widens a `varchar` column in place.

## 6. STRING_AGG

**Rule:** convert the input to `varchar(max)` when the result can exceed 8,000 bytes.

**Why:** the result type of `STRING_AGG` follows the input type. With a `varchar(n)` input the result is
capped at 8,000 bytes and fails when it is longer. See PR #23.

## 7. JSON on Fabric

### What is supported

- `JSON_OBJECT` and `JSON_ARRAYAGG` work, including `JSON_ARRAYAGG` with `ORDER BY`, `RETURNING json`, and
  results over 8,000 characters.
- `JSON_ARRAYAGG` returns NULL for an empty set. It skips NULL inputs.

### Traps

- **`CASE … THEN JSON_OBJECT(...) END` inside `JSON_ARRAYAGG` becomes a quoted string.** Wrap the `CASE` in
  `JSON_QUERY` so it stays an object. In general, embed nested JSON values with `JSON_QUERY`.
- **`OPENJSON … WITH` needs `AS JSON` for object columns.** Without it the column is NULL.
  Why: this caused the 2.1.0 bug where logged `additional_info` was always NULL.
- **`FOR JSON PATH` fails as a subquery over warehouse tables** (error 15802). It works at top level, and
  over DMVs.

### Performance

- `JSON_ARRAYAGG` costs the same as `STRING_AGG`.
- `JSON_OBJECT` costs about 4 µs per object more than hand-built JSON with `CONCAT` and `STRING_ESCAPE`
  (100,000 rows: 805 ms vs 444 ms).
- In real `sp_whoisactive` calls there is no measurable difference (254 ms vs 255 ms).

**Open decision:** whether to keep `JSON_OBJECT` or go back to hand-built JSON. See the decisions log.

## 8. Fabric behaviour to plan for

- **DMVs show requests from every database on the endpoint.** Filter on `DB_ID()` or `DB_NAME()` where only
  this warehouse matters.
- **`GETDATE()` and QueryInsights times are UTC.** Don't mix them with local times.
- **`sys.dm_exec_sessions.host_name` is always empty.** Don't rely on it.
- **`SQL_VARIANT_PROPERTY` is not supported** (error 15871).
- **`PARSENAME` handles names longer than 128 characters.**
- **QueryInsights records a session only after it disconnects.** It can take up to 15 minutes to ingest a
  statement. Tests that read QueryInsights must wait for this.

## 9. Readability

**Rule:** for filters, prefer a simple predicate (`LIKE`, or a couple of `REPLACE`s) over a chain of
`CROSS APPLY`s. For housekeeping filters, failing open (showing a row you might have hidden) is acceptable.

**Why:** team preference from the PR #23 review. Simple code is easier to review, and showing an extra row
does no harm.

## 10. Output conventions

**Rule:** `blocking_session_id` is NULL when a request is not blocked (from 2.2.0). In log queries, test for
blocking with `<> 0`, `> 0` or `IS NULL`. Don't use `= 0`.

**Why:** logs written by older versions hold `0` for "not blocked". `<> 0` and `> 0` work on old and new rows.
`<> 0` also finds the negative blocking codes (-2, -3, -4).

## 11. Versioning and releases

- The version appears twice in each script header. Change both.
- A patch release is for fixes. A minor release is for anything that changes output.
- Never change a published release's assets. Ship a new version instead.
- Each GitHub release attaches `sp_whoisactive.sql` and `sp_whowasactive.sql`.
- When a release widens a log column, the README upgrade notes give the `ALTER TABLE` statements.

## Decisions log

| Date | Decision | Why |
|------|----------|-----|
| 2026-12-11 | Keep optional work in `sp_executesql`, validation in one `CASE`, help as compact JSON. | Fabric compiles every statement on each call; a plain-SQL ETA block cost about 10 ms per call (102 vs 92 ms median). |
| 2026-12-11 | Size log columns that hold names as `varchar(512)`; give `ALTER TABLE` steps in the upgrade notes. | UTF-8 `varchar(n)` is n bytes; error 2628 (issue #14 R1). |
| 2026-12-11 | Read `additional_info` with `OPENJSON … WITH (… AS JSON)`. | Without `AS JSON` the value was always NULL (2.1.0 bug). |
| 2026-12-11 | Use a CI collation on both sides for case-insensitive matches. | Fabric and QueryInsights compare text with `Latin1_General_100_BIN2_UTF8`. |
| 2026-12-11 | `blocking_session_id` is NULL when not blocked, released as 2.2.0 (minor), not in 2.1.1. | It changes output, and output changes go in a minor release. Matches Adam Machanic's sp_WhoIsActive. |
| 2026-12-11 | `sp_whowasactive` shows negative blocking codes; `@group_by_query = 1` leaves out statements without a `query_hash`. | Negative codes are real blocking states. A Dev warehouse had no NULL hashes in 438,000 statements over 30 days, so one "NULL" group only mixed unrelated rows. |
| 2026-12-12 | Convert `STRING_AGG` input to `varchar(max)` when the result can exceed 8,000 bytes. | The result type follows the input type (PR #23). |
| 2026-12-12 | Prefer simple filter predicates over `CROSS APPLY` chains; failing open is fine for housekeeping filters. | Team preference from the PR #23 review. |
| 2026-12-12 | Keep team standards and decisions in `.claude/memory/`, read by Claude Code and GitHub Copilot. | One versioned source of truth instead of personal or agent-private memory. |
| Pending | Keep `JSON_OBJECT`, or go back to hand-built `CONCAT` + `STRING_ESCAPE` JSON. | `JSON_OBJECT` is about 4 µs per object slower (805 vs 444 ms for 100,000 rows) but makes no measurable difference in real calls (254 vs 255 ms). Not decided yet. |
