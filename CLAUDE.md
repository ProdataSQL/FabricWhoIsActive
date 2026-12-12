# FabricWhoIsActive

This repo holds Fabric Warehouse versions of two procedures:

- `sp_whoisactive.sql`: a port of Adam Machanic's sp_WhoIsActive to Fabric Warehouse.
- `sp_whowasactive.sql`: shows past activity from QueryInsights (`queryinsights.exec_requests_history`),
  and from the `sp_whoisactive` log table.

## Team memory

The team's shared memory is in [memories/](memories/README.md), at the top of the repo. It is shared with
GitHub Copilot, so it isn't under `.claude/`. Its index, imported below, loads at the start of every session
and lists each memory file and when to read it.

- Follow the T-SQL standards when you write or review T-SQL. They are imported below too. Fabric differs
  from SQL Server in ways that matter (compile cost, collation, UTF-8, JSON support).
- Before running tests, opening a PR or releasing, read
  [memories/testing-and-releases.md](memories/testing-and-releases.md).
- When reviewing or revisiting a choice, check [memories/decisions-log.md](memories/decisions-log.md).
- Record all team memories (standards, lessons and decisions) in `memories/`, with the reason, and add any
  new file to the index. Not in personal or agent-private memory, and not one entry per bug fix.

@memories/README.md

@memories/tsql-standards.md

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
