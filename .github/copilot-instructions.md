# Copilot instructions for FabricWhoIsActive

This repo holds two T-SQL procedures for Microsoft Fabric Warehouse: `sp_whoisactive.sql` (a port of Adam
Machanic's sp_WhoIsActive) and `sp_whowasactive.sql` (past activity from QueryInsights,
`queryinsights.exec_requests_history`).

## Read the team memory

The team's shared memory is in the `memories/` folder at the repo root. It is the single source of truth for
the team's standards, lessons and decisions, shared with Claude Code, and its rules are not repeated here.

**At the start of each session, open and read `memories/README.md` (path from the repo root).** It is the
index: it lists every memory file and when to read it. A link alone is not enough: open the files.

Then, from the same folder:

- **Before you write, change or review any T-SQL, read `tsql-standards.md` in full and follow it.**
- Read `testing-and-releases.md` before you run or change tests, open a pull request, or prepare a release.
- Read `decisions-log.md` when you review a change or revisit an earlier choice.

If you can't open a file, say so, and say that your answer may not follow the team's standards.

Fabric Warehouse is not SQL Server: it compiles every statement on each call, compares text
case-sensitively, stores text as UTF-8, and supports only some JSON features. Don't assume SQL Server
behaviour.

All team memories (new standards, lessons and decisions) go in `memories/`, with the reason, not in this
file. Add any new memory file to the index in `memories/README.md`.

## Repo conventions

- Line endings are CRLF.
- The version appears twice in each script header. Patch release for fixes, minor release for output changes.
- `main` is protected: PRs need 1 approval.

## Tests

Tests run against the FabricDW warehouse in the [Dev] workspace, never PRD:

- `test/Test-WhoIsActive.ps1` and `test/Test-WhoWasActive.ps1` with
  `-Server <endpoint> -Database FabricDW -UseAzLogin -TenantId <tenant>`
- `test/Test-CleanupGuards.ps1` (offline)
