# PR #34 · Split the Gettext backend by locale and domain

[PR #34](https://github.com/BeamLabEU/phoenix_kit_sync/pull/34) compiled the module's
Gettext catalogues as one backend module. `lib/phoenix_kit_sync/gettext.ex` now passes
`split_module_by: [:locale, :domain]` to `use Gettext.Backend`, so each locale/domain
pair compiles as its own module (`PhoenixKitSync.Gettext.T_en_default`, `T_et_default`,
`T_ru_default`) in parallel instead of one long serial compile that blocks every app
depending on the package. Lookups through the backend (`Gettext.dgettext/4` & co.) are
unchanged.

## Related

- Review: [MISTRAL_REVIEW.md](MISTRAL_REVIEW.md)
- Follow-up PR: [#35](/dev_docs/pull_requests/2026/35-db-connection-advisory)
