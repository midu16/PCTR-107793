# Upstream trace: <component>@<version>

## T - Target

<!-- Pinned failed artifact: name, exact version, checksum/commit, where its
     code actually runs. How each fact was established. -->

## R - Replication

<!-- Upstream org/repo, pinned ref, verified commit hash, .upstream/<component>
     path, clone commands used. -->

## A - Anchor

### Failure-to-source mapping

<!-- symbol / stack frame / error message -> local file:line -> upstream file:line@ref -->

### Local vs upstream@ref drift

<!-- Vendoring changes, distribution patches, backports, version skew. -->

### Bisect: introducing commit

<!-- When a last-known-good ref exists: git bisect good..bad, the commit
     found, its upstream PR/issue, and the changelog delta. "Not applicable:
     no known-good ref" is a valid answer. -->

### Designed-pattern walk

<!-- The architectural pattern at play. Hops from entry point -> public
     contract -> internal layers -> primitives, naming the seam crossed at
     each hop, ending where the misbehavior originates. -->

## C - Corroboration

<!-- Upstream issues, PRs, changelog, release notes, tests, docs.
     Cite URLs or clone paths with file:line. -->

## E - Trace chain

| Observed | Local artifact | Upstream@ref | Design intent | Divergence point |
| --- | --- | --- | --- | --- |
| | | | | |

## Classification

<!-- One of: upstream-defect | version-skew | local-divergence |
     usage-violation | environment - with a one-paragraph justification. -->

## Fix directions

<!-- What this trace implies for phase 4. Inputs for fix-engineer. -->
