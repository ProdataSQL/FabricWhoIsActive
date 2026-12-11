# V2 changes

V2 is a rewrite of the Fabric procedure, contributed by Jovan Popovic in
[#3](https://github.com/ProdataSQL/FabricWhoIsActive/pull/3), with follow-ups in
[#4](https://github.com/ProdataSQL/FabricWhoIsActive/pull/4)–[#6](https://github.com/ProdataSQL/FabricWhoIsActive/pull/6).
It focuses on live front-end sessions, transactions, locks, and blocking. It does
not report distributed execution performance. For usage, see the [README](README.md);
for upgrade steps, see the [v2.0.0 release notes](https://github.com/ProdataSQL/FabricWhoIsActive/releases/tag/v2.0.0).

## Summary

- **Session-first:** the query starts from `sys.dm_exec_sessions`, so idle sessions
  holding transactions and locks, including sleeping blockers, are visible.
- **Optional diagnostics:** `@get_transaction_info`, `@get_locks`,
  `@find_block_leaders`, and `@get_additional_info` add transaction, lock,
  blocking-chain, and session-setting columns. Locks and settings are JSON, because
  Fabric has no XML type.
- **Counters are `NULL`:** `CPU`, `reads`, `writes`, and `physical_reads` are kept
  for familiarity but always `NULL`. On Fabric the front-end counters don't measure
  query cost: in testing `cpu_time` was `-1` on every sample and reads did not
  increase with the work.
- **Approximate ETA:** `percent_complete` and `eta_time` estimate progress from the
  most recent successful run of the same `query_hash` in QueryInsights. They are
  estimates, not measurements; `@get_eta = 0` turns them off.
- **Fabric identifiers:** `query_hash`, `query_plan_hash`, `label`, and
  `dist_statement_id` come from the active request, for correlation with
  QueryInsights and other tools.
- **Lower-case name:** the procedure is `dbo.sp_whoisactive`. Fabric object names
  are case-sensitive by default, so the install script drops the old
  `dbo.sp_WhoIsActive`, but only when it is a separate object.

## Output columns

The result always has 30 columns in a fixed order (31 from 2.1, which appends
`sql_command`). Optional columns are present and `NULL` when their option is off.

| Change from V1 | Columns |
|---|---|
| Added (optional) | `tran_start_time`, `locks`, `implicit_tran`, `blocked_session_count`, `additional_info` |
| Added (Fabric identifiers) | `label`, `dist_statement_id` |
| Renamed | `cpu` → `CPU` |
| Always `NULL` | `CPU`, `reads`, `writes`, `physical_reads` |
| Changed meaning | `open_tran_count` (session count), `status` and `database_name` (fall back to the session when idle), `dd hh:mm:ss.mss` and `start_time` (idle time for idle sessions) |

## How the ETA is kept safe

PR #3 proposed removing the ETA because of the risks below. V2 keeps it, with each
risk handled:

| ID | Risk | Handling |
|---|---|---|
| H01 | Used the oldest matching run | Uses the most recent successful run |
| H02 | Division by a zero-length history | Ignores 0 ms history; only estimates from runs of at least 100 ms |
| H03 | `percent_complete` above 100 | `NULL` once elapsed time passes the history |
| H04 | Decimal overflow | Uses `real` |
| H05 | `eta_time` already in the past | Kept, and documented as "overdue versus its last run", a stall hint |
| H06 | Wrong database's history | Only requests in the current database are looked up and matched |
| H07 | Truncated JSON handoff | `nvarchar(max)` throughout |
| H08 | QueryInsights errors breaking monitoring | `TRY/CATCH`: on error the ETA columns are `NULL` |

The engine's own `percent_complete` is used when it reports one, and only the last
14 days of history are searched.

## Fixes

- **Session visibility:** idle transaction holders are shown; sessions with a
  `NULL` `program_name` are no longer hidden; system sessions are excluded; sessions
  without available SQL text are kept (`OUTER APPLY`); idle text falls back to
  `NULL` when connection metadata can't be read.
- **No duplicate rows:** at most one connection and one transaction row per session.
- **Timing:** separate active and idle elapsed time; day counts above 99; no
  overflow for long idle periods; no negative idle time.
- **Statement text:** statement offsets are validated, falling back to the batch
  text; slicing is correct with supplementary Unicode characters.
- **Locks JSON:** resource subtypes are kept separate; 64-bit resource IDs are
  strings; collation-safe aggregation; documents above 8 KB; correct escaping.
- **Blocking chains:** counted with indexed, call-scoped temp tables that expand
  each pair once. They are cleaned up on error and don't change the caller's session
  options or transactions. A 100-session chain is covered by the tests. Collection
  is opt-in because cost can still grow quadratically on long chains.

## Semantics worth knowing

- `tran_start_time` is the oldest visible transaction's begin time, not the time of
  its first log write as in the SQL Server version. It can show an autocommit
  transaction even when `open_tran_count` is 0.
- `blocked_session_count` is a best-effort snapshot of request blocking edges; it can
  count sessions that the row filter hides.
- An empty `locks` result doesn't prove there is no blocking; also check
  `blocking_session_id`.
- Elapsed time and `start_time` describe the whole request or batch, not the
  statement shown in `sql_text`.
- Calling the procedure inside your own transaction is safe: Fabric doesn't support
  `SET XACT_ABORT`, and a caught error leaves the transaction usable.

## Testing

`test/Test-WhoIsActive.ps1` runs the procedure against a Fabric Warehouse with real
sessions (sleeping blocker, blocked DDL, explicit and implicit transactions) and with
synthetic inputs for edge cases: invalid offsets, Unicode, blocking cycles, a
100-session chain, large and escaped JSON, and missing connection metadata. It
creates and removes its own fixture table. Use it only in a test warehouse. It can
sign in interactively or with `-UseAzLogin`.

## References

- [V1 baseline](https://github.com/ProdataSQL/FabricWhoIsActive/tree/fdd20b97d5c6f316389411d15f8970ff57b9266c)
- [Adam Machanic's sp_WhoIsActive (comparison revision)](https://github.com/amachanic/sp_whoisactive/blob/40ac17b8e61a9ae8ead6410ec51c74a480636ea0/sp_WhoIsActive.sql)
- [PR #3: V2 rewrite](https://github.com/ProdataSQL/FabricWhoIsActive/pull/3)
- [Original detailed V2 notes](https://github.com/ProdataSQL/FabricWhoIsActive/blob/90aa0899701442ed6afd5b0f95f4e7e258b1a9a5/V2-changes.md), the version merged with #3, with the full issue list (B01–B22, H01–H08, T01–T10)
