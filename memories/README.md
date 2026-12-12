# Team memory: index

This folder is the team's shared memory for this repo. It sits at the top level because it belongs to the
team, not to one tool: Claude Code (through `CLAUDE.md`) and GitHub Copilot (through
`.github/copilot-instructions.md`) both read this index at the start of each session, then the files below
when the task calls for them. It is versioned in git, so changes are reviewed in pull requests like code.

When the team agrees a new standard, learns something about Fabric that should guide future code, or makes
a decision, add it here, with the reason. Don't keep it in personal notes or in an agent's private memory,
where the rest of the team and the other tools can't see it.

## Files

| File | Holds | Read |
|------|-------|------|
| [tsql-standards.md](tsql-standards.md) | T-SQL standards for Fabric Warehouse, the lessons behind them, and the performance gate | Before writing or reviewing T-SQL (Claude Code loads it every session) |
| [testing-and-releases.md](testing-and-releases.md) | Standards for tests, pull requests, versioning and releases | Before testing, opening a PR or releasing |
| [decisions-log.md](decisions-log.md) | Dated decisions that set direction, with the reason for each | When reviewing or revisiting a choice |

A new memory file must be added to this table, or the tools won't know it exists.

## What belongs here

- **Standards and lessons, not individual fixes.** Add something when it would change how someone writes
  the next piece of code. A one-off bug fix belongs in its PR and the release notes.
- **Give the reason.** Each standard says why: a measurement, an error number, or what went wrong.
- **Only record what was checked on Fabric.** If something is untested, say so.

## Changing it

- People and agents both make changes through pull requests. Agents don't change `main` directly.
- When a standard turns out to be wrong, fix it in the same PR as the code change that showed it.
- Update the `updated` date at the top of a file you change.
- Keep `tsql-standards.md` short. Split it only when it passes about 200 lines, or when a common task needs
  only a small part of it.
