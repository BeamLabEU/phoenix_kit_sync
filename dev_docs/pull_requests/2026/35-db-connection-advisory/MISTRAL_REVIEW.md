# Mistral review of PR #35: Update db_connection to 2.10.3 and require the patched release for Hex consumers

**Reviewer**: Mistral Vibe. Merge `89c034d` (branch `d89aa39`; main had already
picked up 2.10.3 via `9f50c42`). Gate run on the reviewed tree: `mix precommit`
green — compile --warnings-as-errors, format, `deps.unlock --check-unused`,
`mix hex.audit` ("No retired or security advisory packages found"), credo --strict
(2059 mods/funs, no issues), dialyzer passed — and `mix test` 2214 tests, 0
failures with PostgreSQL available.

## What was verified

- **The requirement is resolvable and does what it claims.** `mix.exs` now declares
  `{:db_connection, ">= 2.10.3 and < 3.0.0"}`. ecto_sql asks for `db_connection ~> 2.9`,
  so the intersection resolves to `>= 2.10.3`; Hex consumers get the CVE-2026-133555
  fix pulled into their own resolution because they do not inherit this repo's
  `mix.lock` — the same pattern as the existing decimal floor. The ceiling `< 3.0.0`
  keeps the 3.x line open, matching the core pin's shape.
- **The lock is consistent.** `mix.lock` carries db_connection 2.10.3; `mix deps`
  resolves with no conflict and `deps.unlock --check-unused` passes now that
  db_connection is a used direct dependency (it was previously only transitive).
- **The conformance test pins the boundaries.**
  `test/db_connection_pin_conformance_test.exs` refutes 2.10.2 and 3.0.0, asserts
  2.10.3 and 2.11.0 match the requirement from `Mix.Project.config()[:deps]` — it
  reads the manifest, not the lock, so it tests what Hex consumers actually get.
  Passes (also with `PHOENIX_KIT_PATH` set: only the `phoenix_kit` entry changes
  shape, `db_connection` stays a plain requirement).
- **Docs agree.** The AGENTS.md "Depends on" line lists
  `db_connection >= 2.10.3 and < 3.0.0` exactly as `mix.exs` declares it.
- **No version bump in the PR**, per the repo rule that bumps land with the release
  commit only.

## Other recent direct commits on main (same review pass)

- `a5b3723` (nonce-CSP copy handler): `js_sources/0` matches the `PhoenixKit.Module`
  callback in locked core 3.10.0; the `data-pks-copy` attribute value is the session
  code, drawn from a 32-character alphabet with no characters needing HTML escaping;
  `test/csp_inline_tags_test.exs` and the rendered-markup test in
  `sender_live_test.exs` pass; `node --test test/js/copy_code.test.cjs` passes 4/4.
  One doc nit found here is fixed under PR #34's review (stale AGENTS.md line).
- `9f50c42` / `54f830f` / `5f5be3d` / `a60e566` (lock-only): upgrades only
  (db_connection 2.10.3, ecto 3.15.0, websock_adapter 0.7.2 within `~> 0.5`,
  webtransport 0.5.5, …); `mix hex.audit` reports no retired or advisory packages.

## Findings

No BUGs, no IMPROVEMENTs required. The change is minimal, correctly scoped to the
published requirements, and fully gated.
