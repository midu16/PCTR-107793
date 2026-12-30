# Incident report: <title>

| Field | Value |
| --- | --- |
| Incident | <id> |
| Date | <date> |
| Severity | <SEV1-4> |
| Component | <name>@<version> |
| Environment | <environment file or local> |
| Classification | <upstream-defect \| version-skew \| local-divergence \| usage-violation \| environment> |
| Status | <fixed-validated \| fix-proposed \| mitigated \| open> |

## 1. Executive summary

<!-- Five lines: root cause, classification, replicator status, fix status,
     verification status. -->

## 2. Symptom and impact

<!-- Quantified impact: affected users × duration, SLO error-budget burn. -->

## 3. Environment and access manner

<!-- Where the component runs and how the swarm reached it. -->

## 4. Evidence and timeline

| Time (UTC) | Correlation ID | Event | Source |
| --- | --- | --- | --- |
| | | | <artifact path + anchor> |

## 5. Root cause

<!-- Proximate trigger as a causal chain, then the systemic/latent conditions
     that made it possible or let it go undetected. -->

## 6. Upstream trace

<!-- The trace chain table from 01-research.md, summarized; the introducing
     commit when bisected. -->

## 7. Local replicator

<!-- How to run it; red/green expectations; mechanism proof. -->

## 8. Fix

## 9. Verification

<!-- Red → green evidence from 03-fix/verification.md, the rollback dry-run,
     and post-apply verification if the fix was applied to the target. -->

## 10. Recommendations and prevention

### Action items (blameless; owners and dates filled by the owning team)

| # | Class | Action | Source artifact | Owner | Due | Status |
| --- | --- | --- | --- | --- | --- | --- |
| | detect | <alert/test/dashboard that catches this earlier> | | | | |
| | mitigate | <faster stop-the-bleeding path> | | | | |
| | prevent | <systemic fix: code, config, or process> | | | | |

### Contributing factors (SEV1/SEV2: fault-tree style)

<!-- Latent conditions that allowed the trigger; conditions and roles, never
     individual blame. -->

### What went well / what went poorly

<!-- Detection speed, mitigation speed, tooling, process. -->

## Appendix: artifact index

<!-- Paths to all incident artifacts and evidence files. -->
