---
description: "Point the swarm at a target environment and record its login manner"
agent: swarm-lead
---

Point the swarm at a target environment: $ARGUMENTS

- If this names an existing environment file under `environments/` or `environments/private/`, validate its command wrapper with a harmless command (for example `uname -a` through the wrapper) and report it as the active target.
- Otherwise create the environment file from `environments/TEMPLATE.md` using the login manner provided. Put environments with sensitive details (hosts, key paths, bastions) under `environments/private/<name>.md` — that directory is gitignored. Ask for anything essential that is missing; never guess credentials.
- Record secrets only as references (key paths, ssh-agent identities, env var names) — never inline key material.

Do not start any pipeline phase. Finish by stating the environment name, its access manner, and how to use it: `/troubleshoot <symptom> on <name>`.
