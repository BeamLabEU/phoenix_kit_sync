# Claude review of PR #11: Add PhoenixKit.SchemaPrefix for runtime named-schema (--prefix) support

**Reviewer**: Claude, 2026-12-11. Retrospective pass: the merged diff read against the code as it stands on `main` (`607e485`). DB-backed tests were not run; the review environment has no database. Merge `63171af`. Files: `connection.ex`, `transfer.ex`, `mix.exs`, `test/schema_prefix_conformance_test.exs`.

Both table-backed schemas `use PhoenixKit.SchemaPrefix`, and a conformance test fails when a schema file lacks it.

## Verified

- **The claim holds for every query on the module's own tables.** A grep of `lib/` for the two table names finds them only in the schemas, the migrations, the generated manifest and `SchemaInspector`'s never-synced list: no raw SQL and no string-sourced `from` reads or writes them, so there is no query the schema prefix does not reach. The counters (`reserve_transfer/2`, `settle_transfer/3`) are `update_all` on the schema.
- The core floor the PR raised for `SchemaPrefix` is far below today's `>= 3.10.0`.

## Findings

### NITPICK (not changed): the conformance test is a text match per file

It looks for `schema "phoenix_kit` and `use PhoenixKit.SchemaPrefix` in the same file, so a file with two schemas of which one has the `use` would pass. With two schemas in two files that cannot happen today; a check through `__schema__(:prefix)` would need a configured prefix at test time, which is more machinery than the risk is worth.
