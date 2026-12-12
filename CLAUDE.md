# FabricWhoIsActive

This repo holds Fabric Warehouse versions of two procedures:

- `sp_whoisactive.sql`: a port of Adam Machanic's sp_WhoIsActive to Fabric Warehouse.
- `sp_whowasactive.sql`: shows past activity from QueryInsights (`queryinsights.exec_requests_history`),
  and from the `sp_whoisactive` log table.

## Standards and decisions

- Follow the T-SQL standards when you write or review T-SQL. They are imported below, so they load with this
  file. Fabric differs from SQL Server in ways that matter (compile cost, collation, UTF-8, JSON support).
- Before running tests, opening a PR or releasing, read
  [.claude/memory/testing-and-releases.md](.claude/memory/testing-and-releases.md).
- When reviewing or revisiting a choice, check [.claude/memory/decisions-log.md](.claude/memory/decisions-log.md).
- Record new standards, lessons and decisions in `.claude/memory/`, with the reason. Not in personal or
  agent-private memory, and not one entry per bug fix. See [.claude/memory/README.md](.claude/memory/README.md).

@.claude/memory/tsql-standards.md

## Repo conventions

- Line endings are CRLF.
- Commit with `git commit -F <file>`. Don't combine `-m` with `-F`.
- `main` is protected: a PR needs 1 approval. The repo owner merges their own PRs with admin bypass
  (`gh pr merge --merge --admin`). Don't merge PRs yourself unless asked.
- The version appears twice in each script header. A patch release is for fixes, a minor release for
  anything that changes output. Never change a published release's assets.

## Tests

Run tests against the FabricDW warehouse in the [Dev] workspace. Never against PRD.

```powershell
./test/Test-WhoIsActive.ps1  -Server <endpoint> -Database FabricDW -UseAzLogin -TenantId <tenant>
./test/Test-WhoWasActive.ps1 -Server <endpoint> -Database FabricDW -UseAzLogin -TenantId <tenant>
./test/Test-CleanupGuards.ps1
```

`Test-CleanupGuards.ps1` runs offline. `Test-WhoWasActive.ps1` waits for QueryInsights to ingest, which can
take several minutes.
