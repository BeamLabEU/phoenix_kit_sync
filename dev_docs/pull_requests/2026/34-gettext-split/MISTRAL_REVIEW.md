# Mistral review of PR #34: Split the Gettext backend by locale and domain

**Reviewer**: Mistral Vibe. Merge `56867cb`, branch `adb8a9f`. Diff: one file,
`lib/phoenix_kit_sync/gettext.ex` (+6/-1). Gate run on the reviewed tree:
`mix precommit` green (compile --warnings-as-errors, format, deps.unlock
--check-unused, hex.audit, credo --strict, dialyzer) and `mix test` 2214 tests,
0 failures with PostgreSQL available.

## What was verified

- **The locked Gettext supports the option.** `mix.lock` pins gettext 1.0.2, whose
  compiler handles `split_module_by` (`deps/gettext/lib/gettext/compiler.ex:407`,
  documented at `deps/gettext/lib/gettext.ex:522`) and compiles each group with
  `Kernel.ParallelCompiler.async/1` by default — the parallel-compile claim in the
  code comment is real, not aspirational.
- **The split modules actually compile.** `_build/dev/lib/phoenix_kit_sync/ebin/`
  carries `Elixir.PhoenixKitSync.Gettext.T_en_default.beam`, `T_et_default`,
  `T_ru_default` beside the backend; dialyzer analyzed them without complaint.
- **Lookups are unchanged.** `test/phoenix_kit_sync/gettext_catalogue_test.exs` reads
  the compiled backend the way the UI does — `known_locales/1` still returns
  `["en", "et", "ru"]`, and every per-locale `dgettext`/`dngettext`, status-label and
  tab-label test passes through the backend module.
- **Host compiles still work.** `priv/` ships in `package().files`, so a Hex consumer
  has the `.po` files at compile time and gets the same split modules.
- `mix gettext.extract --merge` is unaffected: it reads `priv/gettext`, not compiled
  modules.

## Findings

### IMPROVEMENT - MEDIUM (applied): the split compilation itself was unpinned

Nothing asserted that the backend really compiles split — if someone reverted
`split_module_by`, every test would still pass (lookups are identical either way).

**Resolution:** Fixed. `gettext_catalogue_test.exs` now has a test asserting one
compiled module per locale and domain (`PhoenixKitSync.Gettext.T_<locale>_default`
is loaded for `en`/`et`/`ru`), so the compile-time behaviour the PR exists for is
locked in. 12 tests, 0 failures.

### NITPICK (fixed, adjacent direct commit `a5b3723`): stale "JS hooks: none" line in AGENTS.md

The nonce-CSP commit added `js_sources/0` (the `data-pks-*` listener bundle), but the
Conventions line still read "JS hooks: none." without mentioning the bundle.

**Resolution:** Fixed in `AGENTS.md`: the line now points at `js_sources/0` and the
"Content-Security-Policy" section. (Verified while here: `js_sources/0` is a real
`PhoenixKit.Module` callback in the locked core 3.10.0 — `deps/phoenix_kit/lib/phoenix_kit/module.ex:586`
— and the returned map matches its spec; the copy-button markup in `Web.Sender`
carries `data-pks-copy` with the `.copy-icon`/`.check-icon` classes the bundle swaps;
the node suite `test/js/copy_code.test.cjs` passes 4/4.)

No BUGs found.
