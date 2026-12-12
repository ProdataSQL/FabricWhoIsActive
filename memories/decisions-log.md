---
name: decisions-log
description: Dated team decisions that set direction or standards, with the reason for each. Read when reviewing or revisiting a choice.
updated: 2026-12-12
---

# Decisions log

Decisions that set direction or a standard, oldest first. Individual bug fixes belong in PRs and release
notes, not here. When a decision changes, add a new row that says what it replaces.

| Date | Decision | Why |
|------|----------|-----|
| 2026-12-11 | V2 design: start from sessions, report front-end activity only, return structured columns as JSON, keep DMV CPU and read counters NULL (PRs #3 and #4). | Request-only queries missed sleeping blockers. Fabric has no XML type. The DMV counters were tested and don't describe distributed work. |
| 2026-12-11 | Keep the approximate ETA as an opt-out hint, with a README warning (PR #4). | On Fabric a long request just shows `EDC_EXEC`; "running longer than its last successful run" is the only live hint of a stall. |
| 2026-12-11 | Name procedures in lower case (`dbo.sp_whoisactive`) (PRs #4 and #6). | Fabric names are case-sensitive; one spelling avoids two procedures side by side. |
| 2026-12-11 | A fixed set of columns in a fixed order; optional columns are NULL when off (PR #8). | Callers and log tables can rely on the shape. |
| 2026-12-11 | Optional work runs as dynamic SQL; validation is one `CASE`; help is compact JSON (PRs #12 and #15). | Fabric compiles every statement on each call; a plain-SQL block cost about 10 ms per call. |
| 2026-12-11 | Build JSON with `JSON_ARRAYAGG` and `JSON_OBJECT` (PR #15). | Same output as hand-built JSON, easier to read, and arrays have a fixed order. |
| 2026-12-11 | Patch releases carry fixes only; output changes wait for a minor release (2.1.1 and 2.2.0, PRs #15 and #16). | Callers can take a patch without checking their code. |
| 2026-12-11 | `blocking_session_id` is NULL when not blocked (PR #16). | Matches Adam Machanic's sp_WhoIsActive. |
| 2026-12-11 | Installing stays one SQL script per procedure; automated installers are optional (issue #19). | The project is two procedures, and running a script is simple enough. |
| 2026-12-12 | Favour `LIKE` over `CROSS APPLY` for filters: one simple predicate, no `CROSS APPLY` chains or whole-string functions. Failing open is fine for housekeeping filters. | Started as a preference from reviewing PR #23, then measured on Dev. Speed: PR #23's `CROSS APPLY` filter made the default 60-minute `sp_whowasactive` call 322% slower (575 ms to 2,427 ms), and the filter alone over 30 days took about 72 seconds more (73 s against 0.47 s). For a 7-day window it took 75 s against 1.6 s. Readability: 166 tokens and 5 nested query blocks against 33 tokens and none. Real data: in 30 days, the simple filter and the 18-case filter hid exactly the same rows; all 1,936 calls were `EXEC sp_set_session_context`. |
| 2026-12-12 | `sp_whowasactive`'s housekeeping filter is one prefix `LIKE`: `EXEC`, whitespace, `sp_set_session_context`, then a character that can't continue the name. Hand-typed `EXECUTE`, `sys.` and bracketed forms stay visible. | Fabric clients only send `EXEC sp_set_session_context`. The prefix `LIKE` costs about the same as no filter (1.6 s vs 1.7 s for 7 days), and the name check keeps custom procedures such as `sp_set_session_context_custom` visible. |
| 2026-12-12 | Accept the theoretical risk that hand-typed `sys.`, `EXECUTE` or bracketed `sp_set_session_context` calls show in `sp_whowasactive`. Revisit only if someone reports it as a bug. | In 30 days on Dev none of those spellings occurred (0 of 456,431 statements; all 1,936 calls were `EXEC sp_set_session_context`). Catching them with `CROSS APPLY` would add 1.9 s to every default call; four prefix patterns would add an estimated 2–3%. The only effect of missing them is an extra row. |
| 2026-12-12 | Keep team standards in `.claude/memory/`, in three files, read by Claude Code and GitHub Copilot. Changes go through pull requests. | One versioned, reviewed source of truth for people and both tools. |
| 2026-12-12 | Keep `JSON_ARRAYAGG` + `JSON_OBJECT`; don't go back to hand-built `STRING_AGG` JSON. Confirms the 2026-12-11 decision after measuring it. | Measured on Dev under heavy locking (one transaction on 60 tables, 42,502 characters of lock JSON): 869 vs 873 ms with `@get_locks = 1`, 945 vs 949 ms with all options, byte-identical output. The bulk-only cost (about 4 µs per object; 805 vs 444 ms for 100,000 rows) doesn't show in real calls, so the simpler, safer code stays. |
| 2026-12-12 | Add a performance gate: a change that can affect query time is benchmarked against `main`, and a regression above 10% or 100 ms on the default call, or above 25% on longer windows, needs a written justification weighed against how often the case occurs. Not required for every change. | PR #23 reported only correctness tests. Its housekeeping filter made the default `sp_whowasactive` call 369% slower (639 ms to 3.0 s) and 1-day and 7-day calls about 80 s, for spellings with 0 occurrences in 456,431 statements. A single prefix `LIKE` timed the same as 2.2.0. |
| 2026-12-12 | Move the team memory from `.claude/memory/` to `memories/` at the repo root. Its `README.md` is the index; Claude Code and Copilot both read it at the start of each session, and every team memory goes in this folder. Replaces the folder in the "Keep team standards in `.claude/memory/`" row. | The memory belongs to the team and is shared by Claude Code and Copilot, so it shouldn't sit under one tool's folder. Reading the index first tells either tool what memories exist and when to read each one. |
