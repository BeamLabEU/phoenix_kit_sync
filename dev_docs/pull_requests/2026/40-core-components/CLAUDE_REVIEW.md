# Claude review of PR #40: Use core's shared pieces: migration reader and components

**Reviewer**: Claude, 2026-12-31. **Status when reviewed**: open, head `45a2b22`; merged into `main` by this review, with the fixes below on top. Author: @mdon. Contains the closed #39.

**What was run**: on the merge with the fixes, against core 3.15.0 from Hex: `mix test` with the test database (2279 tests, 0 failures, the DB-backed tests of #37, #38 and #40 included), the unit suite without one, every step of `mix precommit` and `mix gettext.extract --check-up-to-date`, all clean.

## Verified

- **Core has what the PR waited for.** `PhoenixKit.Migrations.ModuleChain` and `Utils.Date.for_viewer/3` are in core 3.15.0 on Hex. The floor is now 3.15.0: on 3.14.1 the module does not compile.
- **Same version read.** `ModuleChain` with `marker_prefix: "pksyn_schema:"` parses the marker as the old reader did, and an unmarked table still reads 0. The difference is the intended one: an unreadable catalog raises and is not taken for "not installed".
- **The constraint guard** checks the same name, table and schema as the old one.
- **The dialog keeps its behaviour.** Escape and the backdrop push `close_approval_modal`; core's guard asks for a second attempt once a denial reason has been typed.
- **CSP.** `fit` renders an inline script, and core puts the page's nonce on it.
- **The `mix.lock` conflict** was resolved to `main`, which is on core 3.15.0 already.

## Findings

### IMPROVEMENT - HIGH (fixed): the `needs_unreleased_core` exclusion would have stayed on

The PR excludes its own version-reader tests from every default run until core is released. With the release out, that would have kept them from ever running. The tag and the exclusion are gone, and the constraint tests accept only core's `$pk_guard$` form, not either form.

### IMPROVEMENT - MEDIUM (fixed): lead cells were cut off without an ellipsis

A lead body cell in a `fit` table gives up its width and hides what overflows. Core asks for the text to be in a `truncate` element. None of the four tables had one, so a long site URL or table name was cut mid-letter with no way to read the rest. Each now truncates, with the full text in `title`.

### IMPROVEMENT - MEDIUM (fixed): the Send page ignored the viewer's time zone

"Connected" on the receiver card went through `for_viewer(dt, nil)`, so it showed the site's zone while the History dialog showed the admin's own. The card now gets the page's scope, as the dialog does.

### BUG - MEDIUM (older than the PR; fixed): a sender could crash the sync page with one number

`size_bytes` comes from the peer and is accepted as any integer. One past a float's range raises in the division into units, in the old helper and in core's `Format.bytes/2` alike, and takes the page down on every render. `format_bytes/1` shows a dash for anything past a Postgres bigint.

### NITPICK (fixed)

- The dialog's buttons were inside the scrolled content; they are in core's `:actions` slot.
- Counts on the connections pages use the page language's separators (`Number.format(n, locale: :current)`): `1,234` reads as a decimal in Estonian and Russian.
- The swapped blocks were left at their old indentation.

### Found on `main` while running the gate (fixed)

- `mix.lock` still named `comeonin`, which `bcrypt_elixir` 4.0 no longer needs, and `mix precommit` refuses an unused entry.
- One test in `prepare_test.exs` reads the database but was not tagged `:integration`, so the suite failed without one.

### NITPICK (not changed)

- `History.format_bytes/1` and `ConnectionsLive.format_bytes/1` still wrap the same core helper; the second one is pinned by a test for peer values, the first only sees stored ones.
- `expected_schema.ex` is generated, and core 3.15.0's generator now writes a shorter `materialize`. The current file still works. Left for the next change to the chain, which regenerates it anyway.

## Verdict

Merged.
