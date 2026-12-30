# Incident: <title>

| Field | Value |
| --- | --- |
| ID | <YYYY-MM-DD-slug> |
| Opened | <date, UTC> |
| Severity | <SEV1 \| SEV2 \| SEV3 \| SEV4> |
| Component | <name>@<version> |
| Target location | <absolute path / repo URL / not locally available> |
| Environment | <environments/<name>.md or local> |
| Access manner | <command wrapper, or local> |
| Classification | <pending> |
| Status | <triage \| diagnosing \| tracing \| replicating \| fixing \| mitigated \| reported> |

## Symptom

<!-- Observed failure, expected behavior, first seen (UTC), who reported it. -->

## Triage

### Blast radius
<!-- Who/what is affected, since when (UTC), ongoing? spreading? -->

### Change-first
<!-- What changed near onset: deploys, config, feature flags, cert/secret
     rotations, dependency bumps, load, infra events. "Nothing found" is a
     valid answer only after checking each source. -->

### Mitigation proposal (approval required before execution)
<!-- Option | exact command through the wrapper | cost | risk.
     Record: proposed / approved by / executed / observed effect. -->

## Timeline (UTC)

| Time (UTC) | Correlation ID | Event | Source |
| --- | --- | --- | --- |
| | | | evidence/<file>:<line> |

## Scans

<!-- Service scan (RED + Golden Signals) and resource scan (USE) results per
     docs/playbook.md Appendix A, with captures in evidence/.
     "Not applicable: <why>" is acceptable. -->

## Environment

<!-- Runtime, versions, configuration, deployment topology, constraints. -->

## Hypotheses

| ID | Hypothesis | Prior | Supporting evidence | Refuting evidence | Discriminating test | Status |
| --- | --- | --- | --- | --- | --- | --- |
| | | | | | | |

<!-- At least two rows before convergence; the leading hypothesis must
     survive a refutation attempt; eliminated rows keep their refuting
     evidence. Never delete rows. -->

## Root cause

### Proximate cause
<!-- The trigger: causal chain, every link cited. -->

### Systemic / latent conditions
<!-- The 5-Whys tail: which conditions made the trigger possible or let it go
     undetected? Actionable systemic items feed the report's action table. -->

## Confidence and open questions

<!-- Confidence: low | medium | high, and why. What was NOT established;
     which eliminated hypotheses bound the remaining uncertainty. -->
