# Claude review of PR #16: Standardize AGENTS.md; declare the real core floor so the module compiles

**Reviewer**: Claude, 2026-12-11. Retrospective pass: the merged diff read against the code as it stands on `main` (`607e485`). DB-backed tests were not run; the review environment has no database. Merge `10bd8c7`. Files: `AGENTS.md`, `mix.exs`, `lib/phoenix_kit_sync.ex`, `test/test_helper.exs`, three test files, PR #1's `FOLLOW_UP.md`.

Four things in one PR: AGENTS.md rewritten to the workspace layout, the core floor raised to the version `nav_tabs variant={:border}` needs, `version/0` read from `mix.exs`, and the test helper's `psql -lqt` listing replaced by core's `PostgresPreflight`.

## Verified

- **`@version Mix.Project.config()[:version]`** is read while this project is on Mix's stack, also when the package compiles as a dependency, and a change to `mix.exs` recompiles the project, so `version/0` cannot lag behind a bump. The module test compares against the same source.
- **The floor** closed the compile failure PR #15 opened (see that review).
- **`Code.ensure_loaded!(PhoenixKitSync)` in `module_test.exs`** is right: `function_exported?/3` answers `false` for a module that is not loaded yet.
- The preflight is called unconditionally today; the `Code.ensure_loaded?` fallback the PR carried went away with the floor that made it unnecessary.

## Findings

### NITPICK (fixed): the test helper's warnings lost a line break, and two of them pointed the wrong way

The PR replaced the two-line "… will be excluded. / Run: createdb …" messages by one line with the second sentence glued on after a run of spaces ("… will be excluded.       The reason is printed above."). In the `rescue` and `catch` branches the sentence was also untrue: those run after the preflight passed, so nothing was printed above and the reason is the `Error:` line below. Fixed in `test/test_helper.exs`: the first message is two lines again, and the other two read "Could not prepare the test database" (the connection worked; building the schema did not) followed by their `Error:` line.

### NITPICK (fixed): a mangled link in PR #1's FOLLOW_UP.md

The PR replaced a link to a file on the author's machine and left the opening half of the markdown link behind (`[feedback_pr_followups.md]the agent memory note …`). Now plain text.

### NITPICK (fixed): AGENTS.md described `mix test.setup` as `ecto.create` alone

The alias in `mix.exs` runs `ecto.create` and then `ecto.migrate`. AGENTS.md says so now. Whether the `ecto.migrate` step does anything useful (the schema is built by `test_helper.exs`, and the test repo has no migrations directory) could not be checked without a database; the alias is unchanged.

### NITPICK (fixed, adjacent): a stale floor in the `PhoenixKitSync.Migrations` moduledoc

It still said the package requires core 3.5.0; the requirement has been 3.10.0 since `f7fc45d`. One number in a doc string, no statement touched.
