# Claude review of PR #37: Fix raw Elixir terms in error messages on the Send, Receive and connection sync pages

**Reviewer**: Claude, 2026-12-28. **Status when reviewed**: open, head `d6d2362`, not merged by this review. Author: @timujinne.

**What was run**: on a trial merge of #38 (which contains this PR up to its head) with `main` (`9fc9111`): `mix compile --warnings-as-errors`, `mix format --check-formatted`, `mix credo --strict`, `mix gettext.extract --check-up-to-date` clean; unit suite 610 tests, 0 failures. **What was not**: the DB-backed tests, which are most of this PR's own (no database in the review environment); they were read. The author reports a full green run on the branch before `main` moved to core 3.14.1.

## Verified

- **The database's sentence stays on this site.** The new `Errors.message/1` clause for a `Postgrex.Error` could have reached a peer through a caller of `message/1`. It does not: both sockets and the channel answer peers through `public_message/1`, which passes only atoms and `{:rate_limited, n}`, and `ApiController.render_json_error/4`, the one peer-facing caller of `message/1`, is given atoms.
- **The refused-connection text is the true one.** `WebSocketClient.start_link/1` turns every failure of the upgrade into `:offline`, a wrong or used code included.
- **`sync_error_message/1` logs once per failed table.** `unworded_failure/1` logs as a side effect of building a text, which would repeat on every render if a template called it. Its only callers build the stored result of a finished table.
- **Log content.** The new create-table log line prints the whole reason, but the statement is DDL, so there is no row value for the driver to quote. `reason_shape/1` withholds the rest, and its `elem/2` guard is safe on an empty tuple (a failing guard falls through).
- **Catalogues.** Three new strings, filled in `et` and `ru`, no fuzzy entry; the rest of the diff is the replaced strings and moved references.

## Findings

### IMPROVEMENT - MEDIUM (not changed; for the author): a lost database connection still shows a raw term

`Errors.message/1` ends in `inspect(reason)`. `DBConnection.ConnectionError` has no `postgres` map, so when the pool times out, "Failed to create table" still shows `%DBConnection.ConnectionError{...}` on both pages. The PR lists this as known. It is what the PR set out to remove, and `AGENTS.md` forbids `inspect(reason)` in a flash. A clause for any other exception (`def message(%{__exception__: true})`) with a worded string such as "Database error. See the server log for details." closes it; both create-table paths already log the reason. Not done on `main`, because it needs a new string and would conflict with this PR's catalogues.

### NITPICK (not changed): "is this atom worded" is decided by comparing texts

`sync_error_message/1` tests `Errors.message(reason) == inspect(reason)`. It is correct today and the comment explains it, but it depends on the fallback staying `inspect/1`: whoever changes that fallback silently loses the log line here.

### NITPICK (not changed): the refusing `SessionStore` in `sender_live_test.exs`

Swapping the compiled module is global to the VM. It is restored in `on_exit`, and the file is `async: false`, so it is safe as written; the comment says so.

## Verdict

Good to merge, before #38. Run the DB-backed suite once on top of the current `main`.
