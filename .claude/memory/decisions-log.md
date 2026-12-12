---
name: decisions-log
description: Dated team decisions that set direction or standards, and open ones. Read when reviewing or revisiting a choice.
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
| 2026-12-12 | Prefer simple filter predicates over `CROSS APPLY` chains; failing open is fine for housekeeping filters. | Team preference from reviewing PR #23. |
| 2026-12-12 | Keep team standards in `.claude/memory/`, in three files, read by Claude Code and GitHub Copilot. Changes go through pull requests. | One versioned, reviewed source of truth for people and both tools. |
| Pending | Keep `JSON_OBJECT`, or go back to hand-built `CONCAT` + `STRING_ESCAPE` JSON. | `JSON_OBJECT` is about 4 µs per object slower (805 vs 444 ms for 100,000 rows) but makes no measurable difference in real calls (254 vs 255 ms). |
| Pending | Adopt Semantic Versioning and a CHANGELOG (issue #22). | Under SemVer, output changes like 2.2.0's would be a major release, not minor. Welcomed, not yet agreed. |
