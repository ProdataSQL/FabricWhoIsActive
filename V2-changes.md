# V2 changes: column consolidation and front-end diagnostics

V2 consolidates the Fabric output around Adam Machanic's column names while keeping
the procedure focused on live front-end sessions, transactions, locks, and blocking.
It does not attempt to report distributed execution performance.

The upstream baseline is Bob Duffy's Fabric implementation at
[`fdd20b9`](https://github.com/ProdataSQL/FabricWhoIsActive/tree/fdd20b97d5c6f316389411d15f8970ff57b9266c).

The synchronized fork snapshot at
[`99cd35a`](https://github.com/jovanpop-msft/FabricWhoIsActive/tree/99cd35a586d3bda0a51953a21ed529cde980793f)
adds native `label` and `dist_statement_id` metadata, included in V2. Its historical
sort-order correction does not restore QueryInsights estimation in this procedure.

## Follow-up after merge

The sections below describe V2 as proposed. The maintainers then made these changes,
which supersede the parts of this document that say otherwise:

- **ETA restored, hardened and opt-out.** `percent_complete` is filled again and
  `eta_time` is back after it (30 columns), controlled by a new last parameter
  `@get_eta bit = 1`. The README carries a warning that these are estimates. Each
  risk in the [historical-estimate table](#failure-modes-removed-with-history-based-estimation)
  is handled instead of removed:
  H01 uses the most recent successful run; H02 ignores history of 0 ms and needs
  at least 100 ms; H03 returns `NULL` once elapsed time passes the history, so it
  stays below 100; H04 uses `real`; H05 keeps a past `eta_time` as an "overdue"
  signal; H06 only matches requests in the current database; H07 uses
  `nvarchar(max)`; H08 wraps the lookup in `TRY/CATCH` and returns `NULL` on error.
  The engine's own `percent_complete` is used when it reports one. The lookup only
  searches the last 14 days of QueryInsights history.
  **Why:** on Fabric, a long request sits in `EDC_EXEC` and the DMVs cannot tell
  busy from stalled. "Running longer than its last successful execution" is the only
  live hint of a stall.
- **Performance counters stay `NULL`.** Testing confirmed the V2 argument:
  `cpu_time` was `-1` on every sample, and reads did not scale with work (see the
  README for the numbers).
- **Lower-case name.** The procedure is `dbo.sp_whoisactive` and the file is
  `sp_whoisactive.sql`. Fabric object names are case-sensitive by default, so the
  install script drops the old `dbo.sp_WhoIsActive`, but only when it is a separate
  object from the new procedure (never in a case-insensitive warehouse).
- **Caller transactions verified.** Fabric Warehouse rejects `SET XACT_ABORT`, and
  a caught error inside a caller's transaction leaves it open and usable, so the
  `TRY/CATCH` fallbacks are safe inside caller transactions.

## Change groups

- **Adam columns enabled:** add missing blocking-chain and implicit-transaction
  diagnostics using available front-end metadata and Adam's option names.
- **Adam columns adapted:** expose transaction timing and structured diagnostics,
  documenting where Fabric requires a different representation or meaning.
- **Adam runtime columns retained as unavailable:** preserve familiar names, but
  return typed `NULL` rather than misleading front-end performance counters.
- **Bob-only estimates removed:** remove the ETA column and historical progress
  calculation because they cannot reliably describe the current execution.
- **Fabric identifier extensions:** retain `query_hash` and `query_plan_hash`,
  and include native `label` and `dist_statement_id` for correlation, without
  presenting these fields as execution measurements.
- **Existing output corrected:** make sleeping blockers visible, preserve sessions
  without SQL text, and correct transaction counts, timing, and CPU column casing.

## Consolidated change table

| Group | Affected columns | What changed and why | Notes |
|---|---|---|---|
| Adam columns enabled | `blocked_session_count`, `implicit_tran` | Add distinct direct-and-indirect blocked-session counts with `@find_block_leaders = 1`, including sleeping blockers. Add `ON`/`OFF` identification of mapped implicit/explicit read-write transactions with `@get_transaction_info = 1`. These are front-end diagnostics, not distributed execution metrics. | [N1](#n1-front-end-scope-and-queryinsights), [N3](#n3-transaction-and-blocking-semantics) |
| Adam columns adapted | `tran_start_time`, `locks`, `additional_info` | Add the oldest visible transaction's begin time rather than first-log-write time. Return grouped lock details and supported session settings as JSON instead of Adam's XML. `additional_info` is enabled by `@get_additional_info = 1` and intentionally excludes runtime counters and unsupported subnodes. These are documented adaptations, not exact SQL Server equivalents. | [N3](#n3-transaction-and-blocking-semantics), [N4](#n4-json-instead-of-xml) |
| Adam runtime columns retained as unavailable | `CPU`, `reads`, `writes`, `physical_reads`, `percent_complete` | Return typed `NULL` in all modes instead of reporting local request/session counters or engine progress as distributed performance. `CPU`, `reads`, `writes`, and `physical_reads` use `bigint`; `percent_complete` uses `real`. Do not add memory, execution row-count, or delta metrics. | [N1](#n1-front-end-scope-and-queryinsights), [N5](#n5-output-contract-and-compatibility) |
| Bob-only estimate removed | `eta_time`; historical calculation formerly used by `percent_complete` | Remove `eta_time` entirely because it is not an Adam column and has no reliable replacement here. Remove the QueryInsights-based fallback for `percent_complete`; retain that Adam column only as a typed `NULL`. This removes an unreliable estimate, not a measured completion time. | [N2](#n2-why-the-historical-estimate-was-removed) |
| Fabric identifier extensions | `query_hash`, `query_plan_hash`, `label`, `dist_statement_id` | Keep Bob's query hashes and incorporate the synchronized fork's native request label and distributed statement ID. All four fields come directly from active request metadata and are `NULL` for idle sessions. They support correlation, not performance measurement. `label` is not parsed from SQL text, and no QueryInsights lookup is used. | [N1](#n1-front-end-scope-and-queryinsights), [N5](#n5-output-contract-and-compatibility) |
| Existing output corrected | `sql_text`, `database_name`, `open_tran_count`, `status`, `dd hh:mm:ss.mss`, `start_time`; `cpu` renamed to `CPU`; affected session rows | Start from sessions so idle transaction holders remain visible. Use the session's open-transaction count and fall back to session status when no request exists. Preserve rows when SQL text or connection metadata is unavailable; use batch text when statement offsets are unusable. Slice valid UTF-16 offsets independently of supplementary-character collation rules. Use the active request's database, measure idle time separately from request age, retain day counts above 99, and align `CPU` casing with Adam. Include sessions with `program_name = NULL`. | [N5](#n5-output-contract-and-compatibility), [N6](#n6-session-visibility-and-text-corrections) |

<a id="bugs-fixed-and-failure-modes-eliminated-in-v2"></a>

## Bugs

This inventory includes earlier V2 fixes and subsequent hardening, with one issue
per row. Each entry identifies the affected output, the problem, and the correction
so the author can distinguish behavior changes from compatibility adaptations.
The [notes](#rationale-and-compatibility-notes) link back to these issue IDs.

New diagnostic columns are described above; adding a previously absent feature is
not itself a bug fix. Defensive fixes include controlled-input regressions and
preventive safeguards, not only defects observed in live DMV data. Historical
estimation risks and integration-utility changes are separate from live SQL fixes.

### Live output fixes and collector hardening

| ID | Area / affected output | Problem addressed | V2 correction and reason |
|---|---|---|---|
| <a id="b01"></a>B01 | Sleeping transaction holders / session rows | A request-only query omitted idle sessions holding transactions, including blockers. | Start from user sessions and retain idle open transactions by default. Active-only and all-session modes remain explicit options. |
| <a id="b02"></a>B02 | Application filtering / session rows | `program_name <> 'QueryInsights'` also rejected `NULL` application names. | Allow `program_name IS NULL` so a missing application name does not hide a session. The monitor and `QueryInsights` application remain excluded. |
| <a id="b03"></a>B03 | System-session filtering / session rows | System sessions could appear in user diagnostics. | Require `s.is_user_process = 1` so system tasks do not overwhelm user-session monitoring. |
| <a id="b04"></a>B04 | Unavailable text / `sql_text`, session rows | `CROSS APPLY` could remove a session when its SQL text was unavailable. | Use `OUTER APPLY`; preserve the session with `NULL` text rather than hiding it. |
| <a id="b05"></a>B05 | Optional connection metadata / idle `sql_text` | Idle text requires connection metadata that the caller may not be allowed to read. | Probe optional connection access separately. Preserve idle sessions with `NULL` text when that source is unavailable instead of failing basic monitoring. |
| <a id="b06"></a>B06 | Optional-metadata row multiplication | Multiple connection records or mapped transactions must not duplicate a session/request row. | Select at most one connection and one oldest transaction row per session from deduplicated request/session mappings. Classify transactions across all mappings without multiplying output rows. |
| <a id="b07"></a>B07 | `open_tran_count` | A request-level transaction count does not cover idle transaction holders. | Use the session's open-transaction count so the value remains available when no request exists. |
| <a id="b08"></a>B08 | `status` | A session without an active request has no request status. | Fall back to the session status so a visible sleeping transaction holder still has a status. |
| <a id="b09"></a>B09 | `database_name` | The session's current database need not be the database of its active request. | Use the active request's database, falling back to the session database when idle. |
| <a id="b10"></a>B10 | `dd hh:mm:ss.mss`, `start_time` | Request age and request start cannot describe an idle session. | Separate active request age from idle age; use last-request-end/login fallback for idle sessions and capture one collection timestamp. Active values still describe the whole request, not the individual statement. |
| <a id="b11"></a>B11 | Elapsed-time day formatting | Two-digit day formatting truncates durations above 99 days. | Keep the complete day count instead of taking only its last two digits. |
| <a id="b12"></a>B12 | Idle-duration arithmetic | Millisecond `DATEDIFF` can overflow for long idle periods. | Use `DATEDIFF_BIG` and bigint arithmetic for idle age. |
| <a id="b13"></a>B13 | Negative idle duration | An idle-start timestamp later than collection time can produce a negative duration. | Clamp future idle ages to zero rather than displaying negative elapsed time. |
| <a id="b14"></a>B14 | Invalid offsets / `sql_text` | Missing, negative, odd, reversed, or out-of-range byte offsets can select incorrect text or cause a negative `SUBSTRING` length, including SQL error 537. | Validate both offsets against batch byte length, including rejecting a finite end equal to that length. Return the available batch for unusable offsets; preserve valid final-character offsets and the `-1` end-of-batch sentinel. |
| <a id="b15"></a>B15 | Supplementary Unicode / `sql_text` | DMV offsets count UTF-16 bytes, while SC collations count a surrogate pair as one character; a supplementary prefix can shift the slice. Different result collations can also conflict in `CASE`. | Slice under a non-SC binary collation using UTF-16 code units, then normalize both fallback and sliced results to the database collation. |
| <a id="b16"></a>B16 | Resource subtypes / `locks` | Grouping only by base resource type can merge distinct subtypes and hide their identity. | Group by `resource_subtype` and expose nonempty subtypes as `resource_type.resource_subtype`, following Adam's naming. Preserve separate modes, statuses, and request counts. |
| <a id="b17"></a>B17 | Resource-ID precision / `locks` | A 64-bit resource identifier can lose precision as a JavaScript number. | Serialize resource IDs as decimal strings; preserve unknown values as JSON `null`. Fixtures cover maximum-width identifiers. |
| <a id="b18"></a>B18 | JSON aggregation collation / `locks` | Mixed collations can make `STRING_AGG` fail. | Apply explicit database collation to aggregation inputs so compatible JSON fragments can be combined. |
| <a id="b19"></a>B19 | Large JSON documents / `locks` | Narrow string expressions can limit aggregation and document size. | Aggregate `nvarchar(max)` expressions; controlled fixtures cover output above 8 KB. |
| <a id="b20"></a>B20 | Description escaping / `locks` | Unescaped quotes, backslashes, or control characters can invalidate JSON. | Escape descriptions and preserve Unicode; controlled fixtures verify round-trip values. |
| <a id="b21"></a>B21 | Blocking-chain collection cost / `blocked_session_count` | Re-expanding accumulated reachability repeats work on processed pairs; long chains can require cubic traversal work. | Snapshot distinct edges into indexed session-local tables and expand only the new frontier. Deduplicate visited pairs and exclude self-reachability. A synthetic 100-session chain expands 4,950 pairs once each; this is not a production latency benchmark. |
| <a id="b22"></a>B22 | Collector scope and caller-state safeguards | Work tables or changed session options must not escape a call, including an error path, or interfere with caller transaction state. | Create work tables in a nested execution scope and disable implicit transaction creation only there. Preserve caller options and transaction count; automatically clean up work tables on success or error. |

### Failure modes removed with history-based estimation

> Superseded by the [follow-up](#follow-up-after-merge): the estimate is restored with each risk below handled.

V2 does not repair or replace the historical estimator; it removes that dependency
from live monitoring. The removed path had these correctness and availability risks:

These are eliminated failure modes, not claims of observed production incidents.
For every entry below, the resolution is removal of the historical calculation,
not a replacement progress or ETA estimator.

| ID | Removed dependency or calculation | Risk eliminated from the live procedure |
|---|---|---|
| <a id="h01"></a>H01 | `FIRST_VALUE(... ORDER BY start_time)` with ascending history order | Chose the oldest matching successful execution, not a recent representative execution. Even a recent execution would not measure current completed work. |
| <a id="h02"></a>H02 | Current elapsed time divided by a zero historical duration | Could cause division by zero and fail the live query. |
| <a id="h03"></a>H03 | Elapsed-time ratio presented as `percent_complete` | A slower current execution could exceed 100%; elapsed-time ratios do not measure completed work. |
| <a id="h04"></a>H04 | Bounded decimal conversion of estimated progress | A sufficiently large ratio could overflow the conversion rather than return a diagnostic result. |
| <a id="h05"></a>H05 | Historical duration added to the current start time | Could produce an ETA already in the past; the duration was an estimate, not a measured completion time. |
| <a id="h06"></a>H06 | Current-database history correlated using only `query_hash` | History did not cover all visible request databases and could associate the wrong database's execution with a request. |
| <a id="h07"></a>H07 | Non-`max` aggregation and `varchar(8000)` JSON buffers | Larger intermediate lists could exceed aggregation/buffer limits and fail or truncate the history handoff. |
| <a id="h08"></a>H08 | Unconditional QueryInsights reads before the live projection | A history-access, availability, or processing failure could prevent basic session monitoring. The delayed source is no longer queried by this procedure. |

### Integration utility fixes and regression protection

These entries affect `test\Test-WhoIsActive.ps1`, not the live result schema or
distributed execution telemetry.

| ID | Utility problem or coverage gap | Correction and reason |
|---|---|---|
| <a id="t01"></a>T01 | An implicit-transaction cleanup exception could replace the error that originally failed a check. | Record cleanup failures separately and preserve the primary failure. Still fail the run when cleanup alone fails. |
| <a id="t02"></a>T02 | Fixed synthetic session IDs could collide with actual test connections and invalidate graph assertions. | Select distinct fixture IDs excluding all real test actors. No external sessions are modified. |
| <a id="t03"></a>T03 | An unfinished DDL waiter can interfere with fixture removal. | Release the blocker, finish or cancel the waiter, and close actor connections before DROP. Report failed cleanup separately. |
| <a id="t04"></a>T04 | A failed CREATE acknowledgement does not establish ownership of an object. | Remove only a confirmed fixture; report an unconfirmed CREATE for inspection rather than automatically dropping it. |
| <a id="t05"></a>T05 | A fixed polling-attempt count does not express a consistent wait duration. | Poll blocking by elapsed time instead of a fixed number of attempts. |
| <a id="t06"></a>T06 | Unavailable SQL text must not break blocking detection in the utility. | Tolerate missing/`DBNull` text while identifying the controlled blocked request. |
| <a id="t07"></a>T07 | Empty active-only output could pass exclusion-only assertions. | Require the real blocked waiter and exclude its sleeping blocker, with optional diagnostics off and on. |
| <a id="t08"></a>T08 | Incorrect lock type/mode/status values could pass structural JSON checks. | Assert exact diagnostic values and groups differing only by those properties, including subtype separation. |
| <a id="t09"></a>T09 | A statement slice extending to the batch tail could pass without a finite-end check. | Add a trailing sentinel after blocked DDL and deterministic finite-end cases; require both preceding and trailing statements to be excluded. |
| <a id="t10"></a>T10 | Wrong elapsed/start values could pass schema-only checks. | Assert exact active/idle timing, login fallback, future-idle clamping, and durations above 99 days. |

Additional regression cases cover Unicode, invalid offsets, long blocking chains,
and collector cleanup/state preservation for [B14](#b14), [B15](#b15),
[B21](#b21), and [B22](#b22).

## Rationale and compatibility notes

### N1. Front-end scope and QueryInsights

The procedure reports what can safely be observed about front-end sessions and
locks now. Local DMV CPU, I/O, memory, or progress values must not be interpreted
as complete distributed execution measurements.

Distributed execution telemetry belongs in a separate QueryInsights workflow.
This repository's operating assumption is approximately 15 minutes of ingestion
delay, so QueryInsights data is not used in the live result. No QueryInsights
query, historical estimate, memory collection, or execution row count is added.
The four Fabric identifier extensions come directly from `sys.dm_exec_requests`.
Hashes and the distributed statement ID identify requests/executions; `label`
preserves the native request label. They are not distributed runtime metrics and
are `NULL` without an active request.

`dd hh:mm:ss.mss` and `start_time` still describe the front-end request's lifetime
or the session's idle period. For a batch or loop, they do not measure the duration
of the individual statement shown in `sql_text` or distributed worker execution.
`wait_info` remains a front-end request wait, not Adam's task-level aggregation.

Related eliminated dependencies: [H06](#h06) and [H08](#h08).

### N2. Why the historical estimate was removed

> Superseded by the [follow-up](#follow-up-after-merge): the maintainers kept the
> estimate as an approximate, opt-out value with a README warning.

Bob's implementation joined a running request's query hash to successful
QueryInsights history, then compared current request elapsed time with a previous
execution's elapsed time to derive progress and ETA.

The synchronized upstream changes history ordering to descending, selecting the
most recent sample instead of the oldest. That corrects sample recency, but does
not make the current request and historical execution reliably comparable.

Those observations are not reliably comparable. A request can contain multiple
statements or a loop, while its current query hash refers to a statement within
that request. Even comparable executions can differ in data volume, contention,
capacity, and cache state. Elapsed-time ratios do not measure completed work.

The estimate could therefore look plausible without measuring actual progress.
V2 removes the estimate rather than silently presenting it as reliable telemetry.
`eta_time` is removed because it is Bob-only; Adam's `percent_complete` name stays
as an unavailable value under the front-end-only contract.

Individual failure modes: [H01](#h01), [H02](#h02), [H03](#h03), [H04](#h04),
[H05](#h05), [H06](#h06), [H07](#h07), and [H08](#h08).

### N3. Transaction and blocking semantics

`tran_start_time` comes from the oldest mapped active transaction, with request
and session transaction mappings combined. Adam documents the time of the first
transaction log write; V2 returns the transaction's begin time instead. An engine
autocommit transaction can be visible even when `open_tran_count` is zero.

`implicit_tran` considers all mapped read-write transactions, not just the oldest.
It is `ON` when any such transaction is named `implicit_transaction`, `OFF` when
visible read-write transactions are explicit, and `NULL` when none is visible or
transaction collection is disabled.

`blocked_session_count` follows positive blocker IDs from one request-edge
snapshot and counts distinct descendants. Duplicate requests do not inflate the
count. Self-blocking edges are excluded, cycles terminate, and a root does not
count itself. Indexed session-local work tables track visited pairs and expand
only the latest frontier; recursive CTEs were unsupported on the tested endpoint.
The nested collection scope removes its work tables on success or error and
preserves caller session options and transaction count.

Collection is opt-in. The number of distinct root/descendant pairs can still grow
quadratically with the number of sessions; frontier traversal does not make
transitive reachability free.

Counts describe visible request edges, including descendants not displayed by
the session filter. An enabled collection with no descendants returns zero;
disabled collection returns `NULL`. The later session and lock reads are not
atomic with the edge snapshot, so this remains best-effort live monitoring.

Related fixes: [B01](#b01), [B06](#b06), [B07](#b07), [B21](#b21), and [B22](#b22).

### N4. JSON instead of XML

Fabric does not provide Adam's XML output type. Both `locks` and `additional_info`
therefore return JSON text, not an XML document with a different extension.

Lock JSON groups resources by database and object, with numeric `request_count`
values for equivalent resource/subtype/mode/status entries. A nonempty subtype is
included in `resource_type` as `type.subtype`, following Adam's qualified naming.
Resource IDs are decimal strings to preserve 64-bit precision in JavaScript.
Object names are not resolved:
V2 returns IDs rather than performing catalog lookups that could themselves wait
behind DDL. Non-object resources retain their resource identifiers and descriptions.

An enabled lock collection with no visible locks returns `{"databases":[]}`.
Disabled collection returns SQL `NULL`. A missing waiting lock does not prove that
there is no blocking; `blocking_session_id` remains important.

`additional_info` contains supported session settings and the active front-end
`command_type`. It omits Adam's execution `row_count`, connection/SQL Agent/task
subnodes, and distributed metrics. `command_type` is JSON `null` for idle sessions.
Disabled collection returns SQL `NULL`. JSON escaping preserves quotes, control
characters, backslashes, and Unicode; JSON objects do not promise property order.

Related lock fixes: [B16](#b16), [B17](#b17), [B18](#b18), [B19](#b19), and [B20](#b20).

### N5. Output contract and compatibility

> After the [follow-up](#follow-up-after-merge), the output has **30 columns**:
> `eta_time` is restored after `percent_complete`, and `percent_complete` is the
> approximate ETA rather than a typed `NULL`.

As proposed, V2 has **29 columns**: 25 names shared with Adam, including five unavailable
runtime columns, plus the Fabric identifier extensions `query_hash`,
`query_plan_hash`, `label`, and `dist_statement_id`.

The remaining inherited columns keep their relative order; `eta_time` is removed,
`cpu` becomes `CPU`, and the five diagnostic columns are appended in this order:
`tran_start_time`, `locks`, `implicit_tran`, `blocked_session_count`, `additional_info`.
The native `label` and `dist_statement_id` extensions follow `additional_info`,
preserving all existing 27 column positions rather than inserting fields into
the inherited output.

All optional columns remain in the result and return `NULL` when their collection
option is disabled. Adam's original instead selects columns according to enabled
features and `@output_column_list`. V2 uses raw numeric output rather than Adam's
default formatted strings and does not implement his formatting/output options.
Matching a column name does not guarantee matching type, nullability, position,
or collection semantics.

Consumers using `INSERT ... EXEC`, positional access, XML processing, the old
lowercase `cpu` name, or removed columns must be updated. This is a Fabric
adaptation, not a schema-compatible replacement for Adam's SQL Server procedure.

### N6. Session visibility and text corrections

By default, V2 includes active user requests and idle user sessions with an open
transaction. `@show_sleeping_spids = 0` excludes idle sessions; `2` includes all
visible user sessions. The monitor connection, system sessions, and the
`QueryInsights` application remain excluded.

Starting from sessions exposes sleeping transaction holders that a request-only
query would miss. `OUTER APPLY` preserves rows without available SQL text. When
connection metadata cannot be read, idle sessions remain visible with
`sql_text = NULL`. Idle text is the last available batch, not necessarily Adam's
last-statement-only representation. Active text uses statement offsets when valid.
Both byte offsets are validated against the batch length. Unusable offsets return
the batch; valid offsets are sliced by UTF-16 code units even under an SC collation.
The active request supplies `database_name`; idle sessions use their session database.

These are correctness and visibility fixes. They do not add distributed runtime
instrumentation or imply that absent DMV rows prove the absence of activity.

Related visibility/text fixes: [B01](#b01), [B02](#b02), [B03](#b03), [B04](#b04),
[B05](#b05), [B06](#b06), [B09](#b09), [B14](#b14), and [B15](#b15).
Status and timing corrections are listed separately as [B08](#b08), [B10](#b10),
[B11](#b11), [B12](#b12), and [B13](#b13).

## Verification scope

The local procedure body was exercised against a Fabric Warehouse daily endpoint
without replacing the installed procedure. Checks covered real sleeping-blocker
and blocked-DDL sessions, explicit and implicit transactions, optional modes,
missing connection metadata, synthetic blocking cycles and duplicate edges,
JSON escaping and large documents, lock subtype/mode/status separation, and the
fixed output schema. Additional checks covered finite and invalid statement
offsets under binary and SC collations, exact timing values, a 100-session blocking
chain, caller options/transaction preservation, and work-table cleanup after errors.

The integration utility uses its own uniquely named fixture table and connections.
The fixture was removed, transactions were rolled back, and connections were
closed. Results apply to that endpoint and caller permissions; they do not prove
identical availability on every Fabric deployment or lower-privileged identity.

## References

- [Bob Duffy's Fabric baseline](https://github.com/ProdataSQL/FabricWhoIsActive/tree/fdd20b97d5c6f316389411d15f8970ff57b9266c)
- [Adam Machanic's comparison revision](https://github.com/amachanic/sp_whoisactive/blob/40ac17b8e61a9ae8ead6410ec51c74a480636ea0/sp_WhoIsActive.sql)
- [Current usage and limitations](README.md)
