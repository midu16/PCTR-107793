---
description: "Full swarm pipeline: root cause, upstream trace, replicator, fix, report"
agent: swarm-lead
---

Run the full troubleshooting swarm on this incident, following `docs/playbook.md` exactly.

Incident input:
$ARGUMENTS

Resolve the target environment first: a named environment under `environments/` (or `environments/private/`), inline login/access details (then create its file from `environments/TEMPLATE.md`), or `local` when the component lives on this machine. If critical intake facts are missing, ask before delegating. Keep every artifact inside the incident directory per the playbook's artifact pattern.
