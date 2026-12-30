---
description: "Phase 2 - TRACE the failure to upstream sources at a pinned ref"
agent: upstream-research
---

Run the TRACE protocol (phase 2 of `docs/playbook.md`) on:

$ARGUMENTS

Replicate the upstream sources under `.upstream/` at the pinned ref, reverse-engineer from the failed component to upstream following the designed pattern, and write `01-research.md` into the incident directory. If no incident directory is referenced, use the most recent matching incident under `incidents/`, or create one.
