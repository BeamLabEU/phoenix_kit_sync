# Claude review of PR #17: Actor and activity logging through core

**Reviewer**: Claude, 2026-12-11. Retrospective pass: the merged diff read against the code as it stands on `main` (`607e485`). DB-backed tests were not run; the review environment has no database. Merge `58603f9`.

The three hand-guarded activity writes (`Connections`, `Transfers`, `ImportWorker`) call core's `PhoenixKit.Activity.log/3`, the LiveViews take the actor from `PhoenixKitWeb.Actor.uuid/1`, and every admin page sets the header trail assigns.

## Verified

- **An audit write cannot undo a status change.** The PR's argument is that core's log never raises. That is not enough inside a transaction: a failed insert there would abort it whatever the caller rescues. The status functions decide under `with_locked_connection/2` (a transaction with `FOR UPDATE`), and `log_sync_activity/4` and the broadcast run on its result, after the commit; `register_incoming/2` does the same. So the claim holds for the reason the code gives ("Audit and PubSub happen after commit"), not only for the one in the PR.
- **Actor.** Every state-changing event in `ConnectionsLive` and `History` reads `Actor.uuid(socket)`; no `phoenix_kit_current_scope.user` access is left in `lib/`.
- **The credential the PR carried along is gone.** As merged, `ImportWorker` still wrote the session code into the activity metadata (`"session_code"`, moved unchanged from the old call). Today it writes `session_ref`, a tag derived from the code, and `secrets_in_logs_test.exs` covers the path.
- The floor the PR raised for `Actor` and `Activity.log/3` is below today's.

## Findings

### NITPICK (fixed): AGENTS.md's verb list missed one

`Connections.regenerate_token/2` writes `sync.connection.token_regenerated`; the list in the "Activity logging" convention named seven verbs and not this one. Added.
