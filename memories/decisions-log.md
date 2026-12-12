---
name: decisions-log
description: Dated team decisions that set direction or standards, with the reason for each. Read when reviewing or revisiting a choice.
updated: 2026-12-12
---

# Decisions log

The decisions in force, one row each, oldest first. Individual bug fixes belong in PRs and release notes,
not here. When a decision changes, update its row in the same PR; git keeps the history.

| Date | Decision | Why |
|------|----------|-----|
| 2026-12-11 | V2 design: start from sessions, report front-end activity only, return structured columns as JSON, and leave DMV CPU and read counters NULL (PRs #3, #4). | Request-only queries missed sleeping blockers. Fabric has no XML type. The DMV counters don't describe distributed work. |
| 2026-12-11 | Keep the approximate ETA as an opt-out hint, with a README warning (PR #4). | A long request on Fabric only shows `EDC_EXEC`; "running longer than its last successful run" is the only live hint of a stall. |
| 2026-12-11 | Name procedures in lower case: `dbo.sp_whoisactive`, `dbo.sp_whowasactive` (PRs #4, #6). | Fabric names are case-sensitive; one spelling avoids two procedures side by side. |
| 2026-12-11 | A fixed set of columns in a fixed order; optional columns are NULL when off (PR #8). | Callers and log tables can rely on the shape. |
| 2026-12-11 | Optional work runs as dynamic SQL; validation is one `CASE`; help is compact JSON (PRs #12, #15). | Fabric compiles every statement on each call; a plain-SQL block cost about 10 ms per call. |
| 2026-12-11 | Build JSON with `JSON_ARRAYAGG` and `JSON_OBJECT`, not hand-built `STRING_AGG` (PR #15; confirmed by measurement 2026-12-12). | Simpler, escapes correctly, and timed the same in real calls under heavy locking (869 vs 873 ms) with byte-identical output. |
| 2026-12-11 | Patch releases carry fixes only; output changes wait for a minor release (PRs #15, #16). | Callers can take a patch without checking their code. |
| 2026-12-11 | `blocking_session_id` is NULL when not blocked (PR #16). | Matches Adam Machanic's sp_WhoIsActive. |
| 2026-12-11 | Installing stays one SQL script per procedure; automated installers are optional (issue #19). | Two procedures; running a script is simple enough. |
| 2026-12-12 | Favour `LIKE` over `CROSS APPLY` for filters: one simple predicate, no `CROSS APPLY` parsing or whole-string functions. | On Dev, PR #23's `CROSS APPLY` filter made the default `sp_whowasactive` call 322% slower (575 ms to 2,427 ms), and the filter alone took about 72 seconds more over 30 days (73 s against 0.47 s). It was also 166 tokens and 5 nested query blocks against 33 tokens and none. |
| 2026-12-12 | `sp_whowasactive` hides client housekeeping with one prefix `LIKE`: `EXEC`, one whitespace character, `sp_set_session_context`, then a character that can't continue the name. Hand-typed `EXECUTE`, `sys.` and bracketed calls stay visible; revisit only if someone reports it (PR #23). | All 1,936 real calls in 30 days (456,431 statements) were `EXEC sp_set_session_context`; the other spellings never occurred. The filter times the same as 2.2.0, keeps custom procedures such as `sp_set_session_context_custom` visible, and missing a hand-typed call only shows an extra row. |
| 2026-12-12 | Performance gate: a change that can affect query time is benchmarked against `main`. A regression above 10% or 100 ms on the default call, or 25% on longer windows, needs a written justification. Not required for every change. | PR #23 reported only correctness tests, and its filter made 1-day and 7-day calls take about 80 s instead of 1.0 to 1.7 s. |
| 2026-12-12 | Keep all team memory in `memories/` at the repo root, with `README.md` as the index. Claude Code and Copilot both read the index at the start of each session. Changes go through pull requests. | One versioned, reviewed source of truth that belongs to the team, not to one tool. |
