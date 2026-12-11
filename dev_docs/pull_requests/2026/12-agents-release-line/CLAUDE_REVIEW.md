# Claude review of PR #12: AGENTS.md: drop the boss-only release prohibition

**Reviewer**: Claude, 2026-12-11. Retrospective pass: the merged diff read against the code as it stands on `main` (`607e485`). DB-backed tests were not run; the review environment has no database. Merge `0efc349`.

Docs only: one sentence removed from "Versioning & Releases" (agents were told not to bump `@version` or edit the CHANGELOG unless asked).

Today's AGENTS.md carries a full release procedure in that section and keeps the part of the old rule that still matters under "Pull requests & commits": version bumps and CHANGELOG entries land with the release commit, not in feature PRs. Nothing contradicts the removal.

No finding.
