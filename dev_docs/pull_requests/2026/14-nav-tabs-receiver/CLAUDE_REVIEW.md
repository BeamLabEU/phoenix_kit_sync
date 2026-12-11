# Claude review of PR #14: Use core's nav_tabs for the receiver tab strip, and fix the daisyUI tabs class

**Reviewer**: Claude, 2026-12-11. Retrospective pass: the merged diff read against the code as it stands on `main` (`607e485`). DB-backed tests were not run; the review environment has no database. Merge `fe632b6`. File: `lib/phoenix_kit_sync/web/receiver.ex`.

The hand-rolled tab strip of `Web.Receiver` becomes core's `<.nav_tabs>`.

## Verified

- The ids the component sends (`"global"`, `"table_details"`) are the two clauses of `handle_event("switch_tab", …)`, and `to_string(@active_tab)` turns the atom assign into the string id the component compares.
- The default variant is used, so the PR needed no core floor of its own (PR #15's `variant={:border}` did).

## Findings

### NITPICK (not changed): the labels are unwrapped strings

`"Bulk Transfer"` and `"Table Details"` are plain strings where the same strip in `ConnectionsLive` uses `gettext`. This is the open TODO in AGENTS.md (`Web.Sender`, `Web.Receiver` and its helpers carry unwrapped strings until the code-based flow gets a route); wrapping two of them here would leave the rest of the page as it is.

### NITPICK (not changed): the template comment tells the history of the change

"This was a hand-rolled copy of core's `<.nav_tabs>` …" describes what the code used to be; the second half (why `to_string/1`) is the part a reader needs.
