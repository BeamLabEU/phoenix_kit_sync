# Claude review of PR #24: Update mint to 1.10.2 for three security advisories

**Reviewer**: Claude, 2026-12-11. Retrospective pass: the merged diff read against the code as it stands on `main` (`607e485`). DB-backed tests were not run; the review environment has no database. Merge `9a1dc0a`. File: `mix.lock`, one entry.

## Verified

- `mix.lock` resolves Mint 1.11.0 today, above the version this PR moved to, and core requires `{:mint, "~> 1.11"}` (already in v3.10.0, this package's floor), so a host on this package's core floor cannot resolve a Mint below the patched one. The packaging limitation `GPT_REVIEW.md` recorded (a lockfile sets no floor for a consumer) is closed by core's requirement rather than by this package.
- `mix precommit` runs `mix hex.audit`, which covers retired releases.

## Findings

### IMPROVEMENT - MEDIUM (not changed, for the maintainer): Finch is used directly and declared nowhere in this package

`ConnectionNotifier` calls `Finch.build/3` and `Finch.stream_while/5` and matches `Finch` and `Mint` error structs, yet `mix.exs` lists neither: both arrive through `:phoenix_kit` (`{:finch, "~> 0.18"}`). It works as long as core keeps Finch as a runtime dependency; a core 3.x that moved its own HTTP calls elsewhere would break this package's pulls inside the admitted range, with nothing in the requirement to say so. A direct `{:finch, "~> 0.18"}` would make the dependency explicit. Not applied: it changes what hosts resolve, and requirement choices in this repo are the maintainer's.
