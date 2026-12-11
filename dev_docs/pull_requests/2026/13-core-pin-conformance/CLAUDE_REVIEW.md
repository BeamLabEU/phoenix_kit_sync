# Claude review of PR #13: Add a conformance test for the :phoenix_kit requirement

**Reviewer**: Claude, 2026-12-11. Retrospective pass: the merged diff read against the code as it stands on `main` (`607e485`). DB-backed tests were not run; the review environment has no database. Squash `8a34319`. File: `test/core_pin_conformance_test.exs`.

A unit test that reads the `:phoenix_kit` requirement and checks it against a list of versions it must admit and a list it must reject.

## Verified

- **It reads the right string.** `committed_requirement/0` takes the first `:phoenix_kit, "…"` in `mix.exs`. In today's file the only earlier mention of the atom is `plt_add_apps: [:phoenix_kit]`, which has no `, "` after it, so the first match is the `pk_dep(:phoenix_kit, ">= 3.10.0 and < 4.0.0")` line.
- **It survives the local override.** With `PHOENIX_KIT_PATH` exported the resolved dep is a path tuple, `resolved_requirement/0` answers `nil`, and the committed literal is used. A committed `path:` dep leaves no literal and the test flunks with the message that says why.
- **The lists moved with the floor.** `@must_admit` starts at 3.10.0 and `@must_reject` holds 3.9.9 and 4.0.0, matching the requirement and AGENTS.md. The test passes in the unit suite (599 tests, 0 failures, run for this review).

No finding. The two version lists are edited by hand on every floor change; each of the five floor changes since has done so.
