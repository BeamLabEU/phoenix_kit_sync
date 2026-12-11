# Claude review of PR #15: Use core nav_tabs for the connections sync tab strip

**Reviewer**: Claude, 2026-12-11. Retrospective pass: the merged diff read against the code as it stands on `main` (`607e485`). DB-backed tests were not run; the review environment has no database. Merge `e6e30fe`. File: `lib/phoenix_kit_sync/web/connections_live.ex`.

The sync view's tab strip becomes core's `<.nav_tabs variant={:border}>`.

## Findings

### BUG - HIGH (fixed by PR #16): the PR used a component value its declared core range did not have

`variant={:border}` is checked at compile time against the component's `attr :values`, and core accepted it only from 2.13.6, while the requirement at merge time still admitted every core 2.x. A host resolving an older core in that range could not compile the package, with an error that reads like an attribute typo. PR #16 raised the floor and `core_pin_conformance_test.exs` asserts it; the landmine is recorded in AGENTS.md. Today's floor (3.10.0) is far above it.

## Verified

- Ids `"bulk"` and `"details"` match the two `handle_event("switch_sync_tab", …)` clauses.
- The labels are `gettext` calls today and both are in the `et` and `ru` catalogues (the catalogue test passes).
