# Claude review of PR #4: Add routing anti-pattern pointer to AGENTS.md

**Reviewer**: Claude, 2026-12-11. Retrospective pass: the merged diff read against the code as it stands on `main` (`607e485`). DB-backed tests were not run; the review environment has no database. Merge `e4f1d7e`.

Docs only, one line: the "Admin routes from `admin_tabs/0`" rule gains a pointer to core's `guides/custom-admin-pages.md`.

The pointer survives in today's AGENTS.md (Conventions, routing: "Never hand-register these LiveViews in a host router … Core's `guides/custom-admin-pages.md` is the reference"), and the guide exists in core. The rule it points at is still the one the code follows: admin LiveViews come from `live_view:` on the tabs, everything else from `Routes.generate/1`.

No finding.
