# Follow-up to the review of PR #37

2026-12-31, Claude, on `main` after the merge, against core 3.15.0.

- **A lost database connection shows a raw term** (IMPROVEMENT - MEDIUM): fixed. `Errors.message/1` words any exception without a `postgres` map as "Unexpected error. See the server log for details.", in `en`, `et` and `ru`. Both create-table paths log the reason already. Test: `errors_test.exs`.
- **"Is this atom worded" is decided by comparing texts** (NITPICK): not changed. It is correct as long as the fallback for an atom is `inspect/1`, which `errors_test.exs` pins.
- **The refusing `SessionStore` in `sender_live_test.exs`** (NITPICK): not changed; safe as written.
