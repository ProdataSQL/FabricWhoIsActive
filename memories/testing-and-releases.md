---
name: testing-and-releases
description: Standards for tests, pull requests, versioning and releases. Read before testing, opening a PR or releasing.
updated: 2026-12-12
---

# Testing and releases

## Running the tests

- **Run tests against the FabricDW warehouse in the [Dev] workspace. Never against PRD.** The tests create
  and drop tables and hold locks.
- Commands:
  - `test/Test-WhoIsActive.ps1 -Server <endpoint> -Database FabricDW -UseAzLogin -TenantId <tenant>`
  - `test/Test-WhoWasActive.ps1 -Server <endpoint> -Database FabricDW -UseAzLogin -TenantId <tenant>`
  - `test/Test-CleanupGuards.ps1` (offline, no database)
- **Add `-Deploy` to install the local script first.** Without it, the test fails if the installed procedure
  differs from the local file.
- **`Test-WhoWasActive.ps1` waits for QueryInsights to ingest its workload,** usually 2 to 15 minutes.

## Writing tests

- **Every fix gets a regression test that reproduces it on Fabric** and checks the exact new value, not
  just the shape of the result.
- **Tests only touch what they create.** Test objects get unique names. Existing tables and sessions are
  never changed, and an object the test can't confirm it created is reported, not dropped.
- **Cleanup must not hide the real failure.** Guard each cleanup step, record its error, and keep going.
  Run `Test-CleanupGuards.ps1` after changing cleanup code.
- **Use synthetic DMV rows for edge cases** that are hard to produce live, such as long blocking chains.

## Pull requests

- **Say what was tested, where, and what wasn't,** including anything not rerun after the last change.
- **Explain each change as problem, old behaviour, fix,** with upgrade steps when an existing table must
  change.
- **Benchmark against `main` when a change can affect query time,** and put the timings in the PR. When
  it's required, how to measure, and the regression budget are in the "Performance gate" section of
  [tsql-standards.md](tsql-standards.md).

## Versioning and releases

- **The version appears twice in each script header.** Change both. The header is stored with the
  procedure, so `OBJECT_DEFINITION` shows the installed version.
- **A patch release is for fixes. A minor release is for anything that changes output.** Hold
  output-changing fixes back from a patch for the next minor release.
- **Installing stays one SQL script per procedure,** run in any SQL editor. Automation is optional.
- **Each GitHub release attaches `sp_whoisactive.sql` and `sp_whowasactive.sql`.** Never change a
  published release's assets; ship a new version instead.
- **Release notes and the README say what callers must change,** including `ALTER TABLE` statements when a
  log column is widened.
- **Check the team memory at each release.** Fix anything the release made untrue, in the release PR.
