---
description: "Phase 4 - formulate the fix and validate it red-to-green on the replicator"
agent: fix-engineer
---

Formulate and validate the fix (phase 4 of `docs/playbook.md`) for:

$ARGUMENTS

If no incident directory is referenced, use the most recent matching incident under `incidents/`. Deliver `03-fix/` (`fix.patch`, `fix.md`, `verification.md`, `upstream-pr.md` when the classification is `upstream-defect`) and return the fix summary and verification status. Do not modify the target: applying a fix to a remote target requires explicit user approval and goes through the environment's command wrapper.
