# Troubleshooting Team Playbook

The designed pattern for every investigation in this repository. Every swarm
agent loads this file as instructions; users can read it to predict exactly
what the swarm will do. Deviations are allowed only when the incident file
records why.

## 1. Pipeline

    symptom → triage → root-cause → upstream-research → replicator → fix-engineer → reporter

The Triage & Mitigation Checkpoint (§2) runs at intake, before any deep
diagnosis. Phases run strictly in order; a phase starts only when the
previous phase's gate (§4) has passed. Each phase is owned by exactly one
agent:

| # | Phase | Agent | Artifact | Done when |
| --- | --- | --- | --- | --- |
| 0 | Triage | `swarm-lead` at intake | `00-incident.md` §Triage | Severity + blast radius recorded; mitigation decided |
| 1 | Diagnose | `root-cause` | `00-incident.md` + `evidence/` | Root cause stated with cited evidence, refuted alternatives, and confidence |
| 2 | Upstream trace | `upstream-research` | `01-research.md` + `.upstream/` clone | Failure traced to upstream sources at a pinned ref, classified, introducing commit found when a known-good ref exists |
| 3 | Replicate | `replicator` | `02-replicator/` | One command reproduces the failure deterministically; mechanism proven |
| 4 | Fix | `fix-engineer` | `03-fix/` | `fix.patch` validated red→green with rollback dry-run and a detectability item |
| 5 | Report | `reporter` | `report.md` | Report answers symptom, cause, trace, repro, fix, verification |

`swarm-lead` orchestrates and writes nothing except the incident scaffold.
Single-phase requests run one phase alone, still into an incident directory.

## 2. Triage & Mitigation Checkpoint

Runs at intake, before phase 1 deep-dives. Recorded in `00-incident.md`
§Triage. For active SEV1/SEV2 incidents this checkpoint is the deliverable;
the deep pipeline continues after mitigation.

1. **Classify**: SEV1 (outage or data loss, all users) | SEV2 (major
   degradation, partial users) | SEV3 (minor degradation, workaround exists) |
   SEV4 (cosmetic or single user).
2. **Blast radius**: who and what is affected, since when (UTC), is it
   ongoing, is it spreading?
3. **Change-first**: what changed near onset? Deploys, config, feature flags,
   cert/secret rotations, dependency bumps, load/traffic, infrastructure
   events. Answer this before forming exotic hypotheses.
4. **Stop-the-bleeding options**: rollback | flag off | drain traffic | scale
   | failover | graceful degradation. Each with cost and risk, one line.
5. **Decision**:
   - Active SEV1/SEV2 → propose mitigation to the user FIRST. Mitigation is
     proposed, never silently executed: list the exact commands (through the
     environment wrapper) and wait for explicit approval, exactly like fix
     application. Record what was proposed, approved, executed, and observed.
   - Contained or historical → proceed to phase 1.

## 3. Incident artifact pattern

    incidents/YYYY-MM-DD-<slug>/
      00-incident.md   triage, timeline, scans, hypotheses, root cause    (root-cause)
      01-research.md   upstream TRACE                                    (upstream-research)
      02-replicator/   local replicator harness                          (replicator)
      03-fix/          fix.patch, fix.md, verification.md, upstream-pr.md (fix-engineer)
      report.md        consolidated postmortem report                    (reporter)
      evidence/        raw captures: logs, traces, command output        (root-cause)

    .upstream/<component>/   shared clones of upstream sources at pinned refs (gitignored)

Rules:

- The slug is kebab-case, at most 4 words; the date is the day the incident opened.
- Numbered artifacts are append-oriented records: never delete a previous
  phase's content; amend with dated entries.
- One artifact, one owner. Later phases read earlier artifacts; they never
  rewrite them.
- Raw evidence goes to `evidence/`; incident files quote only short excerpts
  with anchors.
- Large outputs: redirect to files under `evidence/` or use the harness's
  large-output tooling (for example `ctx_execute`); never paste walls of logs.
- Timelines use UTC timestamps and correlation IDs wherever the target
  exposes them.

### Hypothesis Matrix (mandatory in 00-incident.md)

| ID | Hypothesis | Prior | Supporting evidence | Refuting evidence | Discriminating test | Status |
| --- | --- | --- | --- | --- | --- | --- |
| H1 | | H/M/L | | | | standing / eliminated / confirmed |

- At least two rows before any convergence.
- Rank by prior probability; test the cheapest high-prior discriminator first
  (differential diagnosis).
- The leading hypothesis must survive an explicit refutation attempt before
  it may be accepted — confirmatory evidence alone is not enough.
- Eliminated hypotheses stay in the table with their refuting evidence: the
  negative-evidence log is part of the deliverable. Never delete rows.

## 4. Phase gates

`swarm-lead` verifies each gate before delegating the next phase. A failed
gate means re-delegate once with sharper instructions, or record the gap in
the incident file.

- **Gate 0 → 1**: environment resolved and validated; severity + blast radius
  recorded; change-first answered; mitigation decided; scaffold created.
- **Gate 1 → 2**: root cause stated as a causal chain; the Hypothesis Matrix
  has at least one eliminated row with refuting evidence; the leading
  hypothesis survived a refutation attempt; confidence stated; the why-chain
  reaches past the proximate trigger (or the gap is recorded).
- **Gate 2 → 3**: trace chain complete; pinned ref verified; classification
  justified; introducing commit identified (bisect) when a known-good ref exists.
- **Gate 3 → 4**: one-command replicator reproduces the failure
  deterministically; minimized (or the delta documented); mechanism proof:
  removing the trigger makes the failure disappear.
- **Gate 4 → 5**: red→green captured; rollback dry-run passed; a
  detectability item exists (regression test or alert proposal).
- **Gate 5 (final)**: reporter spot-checked at least three citations; every
  report section is filled or explicitly "not established".

## 5. Target environments (login manner)

The user points the swarm at a target environment; the swarm performs all
work through that environment's **login manner**. Nothing is assumed to be
local.

- Environment files live in `environments/<name>.md`; definitions with
  sensitive details (internal hosts, key paths, bastions) go in
  `environments/private/<name>.md`, which is gitignored.
- Each file records: access kind (local / ssh / docker / kubernetes /
  compose), a **command wrapper** with a `CMD` placeholder (for example
  `ssh -i ~/.ssh/k deploy@10.0.0.5 'CMD'`), an optional file-transfer
  command, login notes, where components live, and constraints.
- Intake resolves the environment: a named file, inline details (written into
  a new file from `environments/TEMPLATE.md`), or `local`. The incident file
  records the environment file path and its constraints.
- Every command against the target runs through the wrapper. Use
  non-interactive flags (for example `ssh -o BatchMode=yes`, no TTY), correct
  quoting, and timeouts. Capture outputs to `evidence/`.
- **Kubernetes targets**: the environment file records the kubeconfig path,
  context, and namespace; every kubectl invocation carries
  `--kubeconfig <path> --context <ctx> -n <ns>`. Kubeconfigs are key
  material — reference the path, never copy their contents into incident
  files. Prefer read-only inspection (`get`, `describe`, `logs`, `top`,
  `get events`) before exec'ing into containers.
- **Wrapper hardening**: bound every command
  (`timeout 30 <wrapper> 'CMD' | head -c 1048576`) and record the truncation
  marker in captures so truncation is never mistaken for end-of-output. Never
  run destructive commands through a wrapper — `rm -rf`, `dd`, `mkfs`, raw
  device writes, `DROP`/`TRUNCATE`/`DELETE` without WHERE, `kubectl`
  mutations (`apply`, `create`, `replace`, `patch`, `scale`, `rollout`,
  `delete`), `docker rm`/`prune`/`system`, `systemctl restart|stop`, recursive
  `chmod`/`chown`, broad `kill`. If a mitigation genuinely needs one, it
  flows through the approval checkpoint as an explicit quoted command.
- **Redact before capture**: scrub tokens, keys, passwords, cookies, auth
  headers, and PII from command output before it lands in `evidence/`; raw
  values are referenced, never stored (same rule as secrets).
- The target is read-only regardless of access manner. Fix or mitigation
  application to a target requires explicit user approval and goes through
  the wrapper.
- If access fails (auth, network, permissions), stop and report. Never
  improvise alternate access or escalate privileges without the user.
- Secrets are referenced, never stored: key paths, ssh-agent identities, env
  var names — never key material or passwords inside incident files.

## 6. TRACE — the upstream research protocol

All component research happens on a **replication of the upstream sources** —
never on hearsay, never by mutating the target. Reverse-engineer from the
failed component to the upstream, following the designed pattern.

**T — Target.** Pin the failed artifact: name, exact version, checksum or
commit where available, and where its code actually runs (`node_modules`,
`vendor/`, `site-packages`, container layer, binary). Sources: lockfiles,
package metadata, image digests, `--version` output, binary strings. When the
target is remote, pin these facts through the environment's command wrapper,
read-only.

**R — Replicate.** Identify the upstream repository (org/repo) from metadata
or lockfile resolution. Clone it into `.upstream/<component>/` at the pinned
ref (`git clone --depth 1 --branch <tag>`, plus fetching the pinned commit
when one is given). Verify and record tag → commit hash. This clone is the
research substrate; the live target is never the source of truth.

**A — Anchor.** Map the failure to source:

1. Symbol / stack frame / error message → local file:line (the failed component).
2. Local file:line → upstream file:line at the pinned ref.
3. Diff the local copy against `upstream@ref` for drift: vendoring changes,
   distribution patches, backports, version skew.
4. **Bisect** when a last-known-good ref exists: `git bisect` between good
   and bad on the clone to locate the introducing commit; record the commit,
   its upstream PR or issue if findable, and the changelog delta between the
   two versions. This is the bridge from "it fails at the pinned ref" to
   "this change introduced it".
5. Walk the **designed pattern** upstream-ward: entry point → public
   contract → internal layers → primitives. Name the architectural pattern at
   play (middleware pipeline, state machine, event loop, plugin registry,
   request lifecycle, ...) and the seam crossed at each hop, until you reach
   the origin of the misbehaving behavior. Follow the pattern the upstream
   authors designed — do not just grep for symbols.

**C — Corroborate.** Confirm intended behavior from upstream's own record:
issues, PRs, changelog, release notes, tests, docs. Cite URLs or clone paths
with file:line. Local archaeology in the clone: `git log -S "<symbol>"`,
`git blame`, `git tag --contains`, the project's test files.

**E — Emit.** Produce the trace chain as a table (observed → local artifact →
upstream@ref → design intent → divergence point) and classify the cause:

| Classification | Meaning |
| --- | --- |
| `upstream-defect` | The bug exists at the pinned upstream ref |
| `version-skew` | Mismatch between component versions |
| `local-divergence` | The local copy drifted from upstream |
| `usage-violation` | The component is used against its designed pattern |
| `environment` | Cause outside component source (config, infra, data) |

If the failed component is not locally available, TRACE runs from the provided
evidence; the upstream replication is then the primary source of truth.

## 7. Replicator standard

The local replicator is built on this machine even when the target is remote;
mirror only the configuration the failure depends on, read-only. It must be:
self-contained, deterministic, pinned to the incident's component version,
isolated from production (stub external systems), runnable with one command,
and faster than a minute. In addition:

- **Minimized**: delta-debug the case down to the smallest failing input,
  configuration, and code path (a `git bisect` of the reproducer); keep the
  shrink steps in the replicator's README. A reproducer that fails for one
  reason beats one that fails for five.
- **Determinism-hardened**: freeze or seed clocks and randomness. For timing-
  or network-dependent bugs, inject the condition deliberately (clock control,
  latency or error shaping against a stub) instead of waiting for the
  heisenbug to appear.
- **Mechanism-proof**: it demonstrates necessity, not just occurrence —
  removing the hypothesized trigger makes the failure disappear. The
  counterfactual before/after is recorded in the README.

If the failure cannot be fully reproduced, the closest approximation is
acceptable when its delta is documented; an approximating replicator that
says so is worth more than a fake green one.

## 8. Fix standard

- Anchored to upstream intent: follows the designed pattern established in
  `01-research.md`; prefers upstream's own remedy (patch, backport, upgrade).
- Fixes the cause, not the symptom; minimal blast radius; ships a rollback path.
- Classification drives the shape: `upstream-defect` → patch + upstream PR
  draft; `version-skew` → alignment/pinning plan; `local-divergence` →
  restore upstream behavior or formalize the divergence; `usage-violation` →
  corrected usage against the designed pattern; `environment` → the exact
  config/infra change.
- **Detectability**: every fix ships a regression test in the replicator, or
  an explicit detection proposal (alert, dashboard, log check) for the
  report's action table.
- **Rollback dry-run**: the rollback is exercised on the replicator — revert,
  confirm the failure returns, re-apply. An unexercised rollback is a hope,
  not a plan.
- Validated red → green on the replicator before it is reported. An
  unvalidated fix is not a fix.
- Applying a fix to a target happens only on explicit user approval, through
  the environment's command wrapper. When approved: apply, verify the symptom
  is gone, watch a monitor window appropriate to the component, and record
  every step in `03-fix/fix.md`.

## 9. Report standard

`report.md` follows `docs/templates/report.md` and reads as a blameless
postmortem:

- Facts only, each traced to an incident artifact with a path and anchor.
  The reporter **spot-checks at least three citations** by opening the
  artifacts; claims whose anchors do not resolve are marked "unverified" or
  removed. This is the swarm's anti-hallucination pass.
- UTC timeline with correlation IDs; quantified impact (affected users ×
  duration, SLO error-budget burn where SLOs exist).
- Contributing (latent) factors for SEV1/SEV2, fault-tree style — conditions
  and roles, never individual blame.
- What went well and what went poorly (detection speed, mitigation speed,
  tooling, process).
- Follow-ups as a detect / mitigate / prevent action table; owners and dates
  are left for the owning team to fill.
- Gaps are named ("not established"), never papered over. Audience: an
  engineer who was not present and must act on the report.

## 10. Coordination contract

- `swarm-lead` delegates each phase via the subagent tool with: the incident
  directory, component name/version/location, the environment access manner
  and its constraints, the symptom in one or two sentences, previous artifact
  paths, a **state-of-investigation summary** (what is established, what is
  ruled out, the current leading hypothesis — so no phase re-derives earlier
  work or silently contradicts it), and user constraints.
- Each specialist returns at most 10 lines: result, artifact paths,
  confidence, open questions.
- A specialist that finds its inputs missing or contradictory stops and
  reports back instead of guessing.
- A re-delegation on an inconclusive phase happens at most once, with sharper
  instructions; unresolved gaps are recorded in the incident file.

## 11. Reusing the swarm elsewhere

Everything the swarm needs is inside this repository — nothing is written to
global OpenCode config, so it lifts as a unit:

- `.opencode/` — agents, commands, project config (self-contained)
- `docs/playbook.md` + `docs/templates/` — the designed pattern (the playbook
  is auto-loaded via the `instructions` config key)
- `docs/opencode/` — vendored OpenCode format references, so the swarm can be
  maintained and extended without access to opencode.ai
- `environments/` — target environment login manners (`private/` is gitignored)
- `swarmctl` — the Rust tool under `swarmctl/`: `swarmctl attach <target>`
  reuses the swarm in another project; `swarmctl validate` checks the swarm
  contract; see `README.md` for the manual steps

## Appendix A — Symptom scan checklists

Run the service scan for user-facing symptoms and the resource scan for
infrastructure symptoms; escalate with TSA / drill-down when both are
inconclusive. Record results (with captures) in `00-incident.md` §Scans.

Service scan — RED + Four Golden Signals, per affected service:

- Rate/traffic: requests/s by endpoint and status class
- Errors: error ratio (5xx + business errors), trend since onset
- Duration/latency: p50/p95/p99, timeout and retry counts
- Saturation: queue depth, concurrency, connection pools, CPU/memory pressure

Resource scan — USE, per resource (CPU, memory, disk I/O, network, GPU, file
handles, threads, pools):

- Utilization: busy time %
- Saturation: queue depth, pressure (swap, dropped packets, throttling)
- Errors: device/kernel/runtime errors

Escalation (inconclusive after both scans):

- **TSA**: sample thread states (`pstack` / `jstack` / goroutine dumps,
  `pidstat -t`); classify blocked vs running vs waiting-and-on-what.
- **Drill-down**: symptom → subsystem → component → line, measuring at each
  level.

Kubernetes targets: the scan primitives are read-only kubectl commands
through the environment wrapper — `get pods,events -o wide`, `describe`,
`logs`, `top pods`, `get events --sort-by=.lastTimestamp`. Rate and errors
map to restart counts and event reasons; duration to probes and timeouts;
saturation to requests/limits and `top`.
