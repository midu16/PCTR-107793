---
description: "Phase 3 - build the local replicator harness"
agent: replicator
---

Build the local replicator (phase 3 of `docs/playbook.md`) for:

$ARGUMENTS

The replicator runs locally on this machine even when the target is remote; mirror only the target configuration the failure depends on, read-only, through the environment's command wrapper. If no incident directory is referenced, use the most recent matching incident under `incidents/`, or create one. Deliver `02-replicator/` and return the run command and reproduction status.
