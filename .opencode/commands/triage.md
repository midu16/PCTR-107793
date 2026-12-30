---
description: "Active-incident fast path: severity, blast radius, change-first, mitigation proposal"
agent: swarm-lead
---

Run only the Triage & Mitigation Checkpoint from `docs/playbook.md` for:

$ARGUMENTS

Classify severity, assess the blast radius, answer change-first, and produce
a mitigation proposal (exact commands through the environment wrapper)
awaiting user approval — mitigation commands are never executed without it.
Record everything in the incident directory's `00-incident.md` §Triage.

Do not start deep-diagnosis phases. Finish by stating that the full pipeline
is available via `/troubleshoot` once mitigation has stabilized the situation.
