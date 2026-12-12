# Copilot instructions for FabricWhoIsActive

This repo holds two T-SQL procedures for Microsoft Fabric Warehouse: `sp_whoisactive.sql` (a port of Adam
Machanic's sp_WhoIsActive) and `sp_whowasactive.sql` (past activity from QueryInsights,
`queryinsights.exec_requests_history`).

## Follow the team's T-SQL standards

When you write, suggest or review T-SQL, follow
[.claude/memory/tsql_standards.md](../.claude/memory/tsql_standards.md). It is the single source of truth for
standards and decisions, shared with Claude Code. Fabric Warehouse is not SQL Server: it compiles every
statement on each call, compares text case-sensitively, stores text as UTF-8, and supports only some JSON
features. Don't assume SQL Server behaviour.

New standards and decisions go in `.claude/memory/`, not in this file.

## Repo conventions

- Line endings are CRLF.
- The version appears twice in each script header. Patch release for fixes, minor release for output changes.
- `main` is protected: PRs need 1 approval.

## Tests

Tests run against the FabricDW warehouse in the [Dev] workspace, never PRD:

- `test/Test-WhoIsActive.ps1` and `test/Test-WhoWasActive.ps1` with
  `-Server <endpoint> -Database FabricDW -UseAzLogin -TenantId <tenant>`
- `test/Test-CleanupGuards.ps1` (offline)
