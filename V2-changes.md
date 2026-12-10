# V2 changes: column consolidation and front-end diagnostics

V2 consolidates the Fabric output around Adam Machanic's column names while keeping
the procedure focused on live front-end sessions, transactions, locks, and blocking.
It does not attempt to report distributed execution performance.

The upstream baseline is Bob Duffy's Fabric implementation at
[`fdd20b9`](https://github.com/ProdataSQL/FabricWhoIsActive/tree/fdd20b97d5c6f316389411d15f8970ff57b9266c).
The fork's first diagnostic revision, `d4d88d8`, also introduced columns that V2
subsequently removes. Those fork-only additions are identified separately below;
they were not Bob's columns.

## Change groups

- **Adam columns enabled:** add missing blocking-chain and implicit-transaction
  diagnostics using available front-end metadata and Adam's option names.
- **Adam columns adapted:** expose transaction timing and structured diagnostics,
  documenting where Fabric requires a different representation or meaning.
- **Adam runtime columns retained as unavailable:** preserve familiar names, but
  return typed `NULL` rather than misleading front-end performance counters.
- **Bob-only estimates removed:** remove the ETA column and historical progress
  calculation because they cannot reliably describe the current execution.
- **Bob-only identifiers retained:** keep valid query identifiers for correlation,
  without presenting them as execution measurements.
- **Existing output corrected:** make sleeping blockers visible, preserve sessions
  without SQL text, and correct transaction counts, timing, and CPU column casing.
- **Fork-only extensions removed:** remove our extra top-level columns to avoid
  expanding the schema beyond the agreed diagnostic scope.

## Consolidated change table

| Group | Affected columns | What changed and why | Notes |
|---|---|---|---|
| Adam columns enabled | `blocked_session_count`, `implicit_tran` | Add distinct direct-and-indirect blocked-session counts with `@find_block_leaders = 1`, including sleeping blockers. Add `ON`/`OFF` identification of mapped implicit/explicit read-write transactions with `@get_transaction_info = 1`. These are front-end diagnostics, not distributed execution metrics. | [N1](#n1-front-end-scope-and-queryinsights), [N3](#n3-transaction-and-blocking-semantics) |
| Adam columns adapted | `tran_start_time`, `locks`, `additional_info` | Add the oldest visible transaction's begin time rather than first-log-write time. Return grouped lock details and supported session settings as JSON instead of Adam's XML. `additional_info` is enabled by `@get_additional_info = 1` and intentionally excludes runtime counters and unsupported subnodes. These are documented adaptations, not exact SQL Server equivalents. | [N3](#n3-transaction-and-blocking-semantics), [N4](#n4-json-instead-of-xml) |
| Adam runtime columns retained as unavailable | `CPU`, `reads`, `writes`, `physical_reads`, `percent_complete` | Return typed `NULL` in all modes instead of reporting local request/session counters or engine progress as distributed performance. `CPU`, `reads`, `writes`, and `physical_reads` use `bigint`; `percent_complete` uses `real`. Do not add memory, execution row-count, or delta metrics. | [N1](#n1-front-end-scope-and-queryinsights), [N5](#n5-output-contract-and-compatibility) |
| Bob-only estimate removed | `eta_time`; historical calculation formerly used by `percent_complete` | Remove `eta_time` entirely because it is not an Adam column and has no reliable replacement here. Remove the QueryInsights-based fallback for `percent_complete`; retain that Adam column only as a typed `NULL`. This removes an unreliable estimate, not a measured completion time. | [N2](#n2-why-the-historical-estimate-was-removed) |
| Bob-only identifiers retained | `query_hash`, `query_plan_hash` | Keep the request identifiers inherited from Bob. They remain useful for correlation, are not performance estimates, and are `NULL` when no active request supplies them. They are additional columns relative to Adam, not newly added V2 columns. | [N1](#n1-front-end-scope-and-queryinsights), [N5](#n5-output-contract-and-compatibility) |
| Existing output corrected | `sql_text`, `open_tran_count`, `status`, `dd hh:mm:ss.mss`, `start_time`; `cpu` renamed to `CPU`; affected session rows | Start from sessions so idle transaction holders remain visible. Use the session's open-transaction count and fall back to session status when no request exists. Preserve rows when SQL text or connection metadata is unavailable; use batch text when statement offsets are unusable. Measure idle time separately from request age, retain day counts above 99, and align `CPU` casing with Adam. Include sessions with `program_name = NULL`. | [N5](#n5-output-contract-and-compatibility), [N6](#n6-session-visibility-and-text-corrections) |
| Fork-only extensions removed | `dist_statement_id`, `session_status`, `transaction_id`, `tran_elapsed_time_ms`, `lock_count`, `estimated_percent_complete` | Remove the six top-level columns introduced by our first diagnostic revision, together with their unused calculations. They are not Adam columns and are not needed for the agreed output. Removal does not imply that every value was wrong: several were valid identifiers or redundant diagnostics. The `request_count` values inside lock JSON remain. | [N5](#n5-output-contract-and-compatibility) |

## Rationale and compatibility notes

### N1. Front-end scope and QueryInsights

The procedure reports what can safely be observed about front-end sessions and
locks now. Local DMV CPU, I/O, memory, or progress values must not be interpreted
as complete distributed execution measurements.

Distributed execution telemetry belongs in a separate QueryInsights workflow.
This repository's operating assumption is approximately 15 minutes of ingestion
delay, so QueryInsights data is not used in the live result. No QueryInsights
query, historical estimate, memory collection, or execution row count is added.
Query hashes remain identifiers only.

`dd hh:mm:ss.mss` and `start_time` still describe the front-end request's lifetime
or the session's idle period. For a batch or loop, they do not measure the duration
of the individual statement shown in `sql_text` or distributed worker execution.
`wait_info` remains a front-end request wait, not Adam's task-level aggregation.

### N2. Why the historical estimate was removed

Bob's implementation joined a running request's query hash to successful
QueryInsights history, then compared current request elapsed time with a previous
execution's elapsed time to derive progress and ETA.

Those observations are not reliably comparable. A request can contain multiple
statements or a loop, while its current query hash refers to a statement within
that request. Even comparable executions can differ in data volume, contention,
capacity, and cache state. Elapsed-time ratios do not measure completed work.

The estimate could therefore look plausible without measuring actual progress.
V2 removes the estimate rather than silently presenting it as reliable telemetry.
`eta_time` is removed because it is Bob-only; Adam's `percent_complete` name stays
as an unavailable value under the front-end-only contract.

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
count itself. The implementation uses iterative JSON sets because recursive CTEs
were unsupported on the tested Fabric endpoint.

Counts describe visible request edges, including descendants not displayed by
the session filter. An enabled collection with no descendants returns zero;
disabled collection returns `NULL`. The later session and lock reads are not
atomic with the edge snapshot, so this remains best-effort live monitoring.

### N4. JSON instead of XML

Fabric does not provide Adam's XML output type. Both `locks` and `additional_info`
therefore return JSON text, not an XML document with a different extension.

Lock JSON groups resources by database and object, with numeric `request_count`
values for equivalent resource/mode/status entries. Resource IDs are decimal
strings to preserve 64-bit precision in JavaScript. Object names are not resolved:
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

### N5. Output contract and compatibility

V2 has **27 columns**: 25 names shared with Adam, including five unavailable
runtime columns, plus Bob's `query_hash` and `query_plan_hash`.

The remaining inherited columns keep their relative order; `eta_time` is removed,
`cpu` becomes `CPU`, and the five diagnostic columns are appended in this order:
`tran_start_time`, `locks`, `implicit_tran`, `blocked_session_count`, `additional_info`.
The six fork-only extensions listed in the table are not part of this contract.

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

These are correctness and visibility fixes. They do not add distributed runtime
instrumentation or imply that absent DMV rows prove the absence of activity.

## Verification scope

The local procedure body was exercised against a Fabric Warehouse daily endpoint
without replacing the installed procedure. Checks covered real sleeping-blocker
and blocked-DDL sessions, explicit and implicit transactions, optional modes,
missing connection metadata, synthetic blocking cycles and duplicate edges,
JSON escaping and large documents, and the fixed output schema.

The integration utility uses its own uniquely named fixture table and connections.
The fixture was removed, transactions were rolled back, and connections were
closed. Results apply to that endpoint and caller permissions; they do not prove
identical availability on every Fabric deployment or lower-privileged identity.

## References

- [Bob Duffy's Fabric baseline](https://github.com/ProdataSQL/FabricWhoIsActive/tree/fdd20b97d5c6f316389411d15f8970ff57b9266c)
- [Adam Machanic's comparison revision](https://github.com/amachanic/sp_whoisactive/blob/40ac17b8e61a9ae8ead6410ec51c74a480636ea0/sp_WhoIsActive.sql)
- [Current usage and limitations](README.md)
