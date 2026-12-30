# troubleshooting-team

A project-local OpenCode agent swarm that takes any failing component through
the full remediation pipeline: root cause → upstream research on a replicated
upstream source tree → local replicator → formulated fix → markdown report.
Everything the swarm needs is inside this repository, so it can be lifted and
reused on any other environment (see `swarmctl attach`).

## Layout

- `.opencode/agents/` — the swarm: `swarm-lead` + 5 specialists
- `.opencode/commands/` — entry points: `/triage`, `/troubleshoot`, `/target`,
  `/rootcause`, `/research`, `/replicate`, `/fix`, `/report`
- `.opencode/opencode.json` — project config; nothing lives in global config
- `docs/playbook.md` — the designed pattern (auto-loaded by every agent)
- `docs/templates/` — artifact skeletons
- `docs/opencode/` — vendored OpenCode format references (offline-safe)
- `environments/` — target environment login manners; `environments/private/`
  is gitignored
- `incidents/` — one directory per investigation (the deliverables)
- `.upstream/` — gitignored clones of upstream sources at pinned refs
- `swarmctl/` — the swarm's Rust tooling: `swarmctl attach <project>` reuses
  the swarm in another project; `swarmctl validate` checks the swarm contract
  (run in CI)

## Golden rules

1. Triage first: severity, blast radius, change-first, and — for active
   SEV1/SEV2 — a user-approved mitigation before deep work. Phases run in
   order: diagnose → trace → replicate → fix → report. Never skip ahead.
2. All component research happens on the upstream replication (`.upstream/`)
   at a pinned ref — never on hearsay, never by mutating the target.
3. Reverse-engineer from the failed component toward upstream, following the
   component's designed pattern.
4. No fix without a replicator: every fix is validated red → green on the
   local replicator.
5. Evidence or it didn't happen: every claim cites a file:line, captured
   output, or URL.
6. The user points the swarm at a target environment and its login manner;
   all work on the target goes through that environment's command wrapper.
7. Swarm members write only inside `incidents/` (root-cause and reporter:
   nowhere else, period). The failing target is read-only; applying a fix
   requires explicit user approval.
8. Each artifact has one owner; later phases read earlier artifacts, never
   rewrite them.

## When you are a swarm member

- `docs/playbook.md` is loaded as your instructions — follow your phase
  contract there.
- If your task lacks an incident directory, use the most recent matching
  incident under `incidents/` or create one per the artifact pattern.
- If your task lacks an environment, check the incident file for the target's
  login manner; if absent, stop and report back. Never assume the target is
  local.
- Return at most 10 lines: result, artifact paths, confidence, open
  questions. Stop and report back rather than guessing.

## When you are the default agent here

`swarm-lead` is this repository's default agent. Anything that smells like a
failure, bug, regression, or misbehavior goes through it.
