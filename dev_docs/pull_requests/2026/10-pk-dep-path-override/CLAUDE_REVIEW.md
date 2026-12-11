# Claude review of PR #10: Add env-gated path override for phoenix_kit deps (local dev)

**Reviewer**: Claude, 2026-12-11. Retrospective pass: the merged diff read against the code as it stands on `main` (`607e485`). DB-backed tests were not run; the review environment has no database. Merge `2e3aac7`. Files: `mix.exs`, `AGENTS.md`.

`pk_dep/3` swaps the Hex requirement of a `phoenix_kit*` dep for `path:` + `override: true` when `<APP>_PATH` is exported.

## Findings

### BUG - MEDIUM (already fixed on main): an exported but empty variable became `path: ""`

As merged, the `case` matched `nil` for "unset" and any other value as a path, so `PHOENIX_KIT_PATH=` (set, empty: what a shell leaves behind after `export PHOENIX_KIT_PATH=` or an unset CI variable) resolved the dep from the project's own directory. Today's clause is `path when is_binary(path) and path != ""`, so a blank value is the Hex pin again. Nothing left to do.

## Verified

- Unset means the published requirement, two-tuple or three-tuple depending on `opts`: `mix hex.publish` sees the same deps as before the PR.
- A path dep that reaches a commit is caught by `test/core_pin_conformance_test.exs` (PR #13): with no requirement string left for `:phoenix_kit`, it fails.
- AGENTS.md still documents the workflow, including the `mix deps.get` that has to run with the variable exported.
