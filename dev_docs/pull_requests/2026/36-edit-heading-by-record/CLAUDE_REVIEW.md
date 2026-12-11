# Claude review of PR #36: Name the connection edit view by its record

**Reviewer**: Claude, 2026-12-11. **Status when reviewed**: open, head `60eb343` on base `c4aea99` (`main` is one lockfile commit ahead, no overlap). Author: @mdon.

**What was run**: the PR's six files laid over `main` (`607e485`): `mix compile --warnings-as-errors`, `mix format --check-formatted`, `mix credo --strict` and `mix gettext.extract --check-up-to-date` clean; unit suite 599 tests, 0 failures. **What was not**: the LiveView tests the PR changes are DB-backed, and neither the author's machine nor the review environment has the database, so the changed assertions in `connections_live_test.exs` have been read, not executed, by anyone. Run that file once with a database before or right after merging.

## What the PR does

The edit view of `Web.ConnectionsLive` follows core's edit-page convention (core's `dev_docs/guides/2026-09-25-admin-header-trail.md`, "Edit pages"): `page_title` is "Edit <name>" (the browser tab), `page_heading` is the name (the header bar), `page_heading_path` is the connection's show view, and the trail stops at `Connections` with no record crumb. Every other view clears the two heading assigns.

## Verified

- **It matches the convention, key by key**, and assigns the three keys itself rather than calling `PhoenixKitWeb.PageHeading.assign_edit/3`. That is what the guide asks of a module whose core floor does not have the helper yet: the floor here is 3.10.0 and the locked, published core 3.11.0 has no `page_heading` at all (only the unreleased checkout does). Until a core with it is out, the header reads `Connections / Edit <name>`, which the guide calls acceptable and the PR description states.
- **The heading cannot stick to another view.** Every `assign(:view_mode, …)` in the file is followed by `assign_trail/2`, and all of them sit under `handle_params/3` or `mount/3`; no event handler changes the view without a patch. Core's own reset (an `on_mount` hook that clears the heading before each `handle_params` after the first) agrees with it: the hook clears, then the edit branch sets it again. The test router does not mount core's hook, so the tests exercise the module's own clearing.
- **Catalogues.** Stripped of the `#:` reference lines that moved, each of the four catalogue diffs is two new entries, `Edit %{name}` and `Untitled`; `et` and `ru` are filled (the same wording core uses for both strings), nothing is fuzzy, and no existing `msgstr` changed. `Edit` stays because the edit buttons still use it.
- **Dead render.** A deep-linked edit page keeps the list title until the socket connects, as before the PR (the record needs a query, gated on `connected?/1`); `page_title` is the one assign LiveView updates the tab from, so the tab follows.

## Findings

### BUG - MEDIUM (not from this PR; fixed on `main`): the edit form could send a blank name to a NOT NULL column

The PR adds an "Untitled" fallback for a blank name, so the question is whether a connection can have one. It cannot: the column is `varchar(255) NOT NULL` and both create paths go through `Connection.changeset/2`, which requires the name. The fallback is unreachable; it is what the guide asks for and costs nothing, so it can stay.

Checking that turned up the opposite hole. `Connection.settings_changeset/2`, the changeset behind the edit form, cast `:name` with no `validate_required` and no length check. The input's `required` attribute accepts a name of spaces, `cast` reads a string of spaces as empty and sets the change to `nil`, and the `UPDATE` then raises a not-null violation, which Ecto does not turn into a changeset error: the LiveView crashed on Save and the admin lost the form. A name over 255 characters raised the same way.

**Fixed** in `lib/phoenix_kit_sync/connection.ex`: `settings_changeset/2` now has `validate_required([:name])` and `validate_length(:name, max: 255)`. Tests: two new cases in `connection_test.exs` (blank, spaces and `nil`; 255 against 256 characters), the existing `settings_changeset` cases now start from a named struct, and a LiveView case in `connections_live_test.exs` (a name of spaces on edit shows the error and keeps the stored name; DB-backed, written but not run here). No conflict with the PR: different files, and a different part of the one test file they share.

### IMPROVEMENT - MEDIUM (not changed; needs core): the name in the header is a `navigate`, the crumb it replaces was a `patch`

Core renders `page_heading_path` with `<.link navigate>`, and has no patch form of it. Every other level of this trail is a `patch`, because show, edit and sync are all this LiveView. A `navigate` to its own URL mounts a new process: the connected `mount/3` runs `load_connections/1`, which reads both lists and starts the status and verification requests to every peer, and only then does `handle_params/3` load the one connection the admin asked for. The record crumb before this PR loaded just that connection. It is the same work as opening the show page from a link, so nothing is wrong, only heavier than it was. The place to fix it is core (a `page_heading_patch`, or letting `page_heading_path` take `{:patch, path}`); not blocking.

### NITPICK (not changed): "the name cannot go stale" holds for this admin's own save only

The comment on the edit clause says a save patches back to the list. A rename by another admin arrives as `{:connection_updated, uuid}`, and that handler reloads the two lists, not `selected_connection`, so the heading (like the form under it, and like the crumb before this PR) keeps the old name until the page is left.

### NITPICK (not changed): the shown name is not trimmed

A blank name becomes "Untitled", but a non-blank one is shown as stored, where core's `PageHeading.display_name/1` trims. Nothing trims a name on save, so `"  Peer "` can be stored; HTML collapses the spaces in the header and browsers trim a tab title, so there is nothing to see.

## Verdict

Good to merge. The one open item is the unexecuted LiveView tests noted at the top.
