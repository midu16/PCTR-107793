# Validation image — ovnkube with stateless mgmt-port ACL defaulted ON

**Image**: `10.6.80.115:5000/openshift/ovnkube:4.22.25-stateless-mgmt-acl` and the same
manifest in the mirror repo `10.6.80.115:5000/openshift/release:4.22.25-stateless-mgmt-acl`.
**Manifest digest (both repos, verified identical)**:
`sha256:243de3c49ed1a63103668acde51acff1073c3c1c2279c3c0cffa97b7d0d611c8`

## What it is
The exact payload image the ovnkube-node DaemonSet runs
(`openshift/release@sha256:0c1d0672...`, mirror of `quay.io/openshift-release-dev/ocp-v4.0-art-dev`)
with ONE change: `/usr/bin/ovnkube` replaced by a static (CGO_ENABLED=0, linux/amd64) build of
ovn-kubernetes @ `c5a1a1ba2d92defe6245caaa342cb021ba311fd3` (origin/release-4.22) +
`../fix.patch` + the validation delta. The delta vs upstream is exactly `validation-build.patch`:
(1) `config.go` package-var initializer sets `EnableStatelessMgmtPortACL: true` — the gate is
defaulted ON in the binary, so only the node image changes (an `ovnkube.conf` key would crash the
stock master sharing that ConfigMap, gcfg is strict); (2) `policy_test.go` BeforeEach pins the gate
false for the pre-existing stateful-path specs so they don't depend on the ambient default
(test-only; first run without it failed 6/10 specs — see build-and-test.log iteration note).
Everything else in the image (ovn-kube-util, ovnkube.sh, OVN/OVS) is byte-identical to base
(md5-verified, verification.txt).

## Reproduce
In `.upstream/ovn-kubernetes` @ c5a1a1ba: `git apply validation-build.patch` (superset of
fix.patch), then `cd go-controller && CGO_ENABLED=0 go build -mod=vendor -o ovnkube ./cmd/ovnkube`
(go1.26.5), `go test -mod=vendor -count=1 -v ./pkg/config/...` and
`go test -mod=vendor -count=1 -v ./pkg/ovn/ -run TestClusterNode -args --ginkgo.focus=AllowFromNode`
(6 config subtests PASS; ginkgo 10/10 PASS). Build context: `podman build --pull=never` with the
`Containerfile` here. **Clone state**: `.upstream/ovn-kubernetes` is left with fix.patch + the
validation delta applied, uncommitted (`git diff` == validation-build.patch), for reproducibility.

## Deployment reference
The DaemonSet must reference `quay.io/openshift-release-dev/ocp-v4.0-art-dev@sha256:243de3c49ed1a63103668acde51acff1073c3c1c2279c3c0cffa97b7d0d611c8`
— nodes resolve it digest-only through the `10.6.80.115:5000/openshift/release` mirror
(registries.conf), where the identical manifest is pushed and skopeo-verified (push.txt).
**Cluster deployment is the swarm-lead's job** — this build had no cluster access/approval.
Artifacts: `Containerfile`, `validation-build.patch`, `build-and-test.log`, `verification.txt`,
`push.txt`, `base-image-md5s.txt`.

---

# Validation image v2 — Fix A2 (stateless ACL + companion reply allow)

**Image**: `10.6.80.115:5000/openshift/ovnkube:4.22.25-stateless-mgmt-acl-v2` and the same
manifest in the mirror repo `10.6.80.115:5000/openshift/release:4.22.25-stateless-mgmt-acl-v2`.
**Manifest digest (both repos, skopeo-verified)**:
`sha256:22a6a6adfd2831915b3650d72232f4195c31550aec66c71abc97dd1acc75d579`
**Deployment reference (digest-pinned, DIRECT repo — see note below)**:
`10.6.80.115:5000/openshift/ovnkube@sha256:22a6a6adfd2831915b3650d72232f4195c31550aec66c71abc97dd1acc75d579`

## What it is (vs v1 / A1)
Same base (`openshift/release@sha256:0c1d0672…`), same single-file delta (`/usr/bin/ovnkube`
replaced by the static build of `c5a1a1ba` + `fix-a2.patch`), but the code is **Fix A2**, the
shape validated live on 2026-12-30: when `--enable-stateless-mgmt-port-acl` is on, the controller
provisions BOTH the from-node ACL with action `allow-stateless` AND a companion
`from-lport 1001 (ip{4,6}.dst==<mgmtPortIP>) allow-stateless` reply allow on the same node switch
(v1/A1 shipped the flip alone and broke kubelet→pod probe replies cluster-wide). A2 also applies
the same stateless verb + a tier-0 port-group-scoped egress companion to the UDN isolation
from-host ACL (`outport == @SecondaryPods && ip.src==…`), which is the second stateful from-node
ACL form OCP creates and would otherwise keep node switches stateful — unit-tested only, not
exercised live. The gate is defaulted ON in the binary (validation-only, same technique and
reason as v1); the upstream patch (`../fix.patch`) ships default-off.

## Reproduce
In `.upstream/ovn-kubernetes` @ c5a1a1ba: `git apply fix-a2.patch` (superset of `../fix.patch`),
then `cd go-controller && CGO_ENABLED=0 go build -mod=vendor -o ovnkube ./cmd/ovnkube` (go1.26.5),
then the unit tests recorded in `v2/build-and-test.log` (config ok; ginkgo AllowFromNode
14/14 PASS; ginkgo "UDN Isolation" 10/10 PASS; pkg/libovsdb ok; upstream default-off variant
re-verified). Build context: `podman build --pull=never` with `v2/Containerfile` (binary in
`v2/ovnkube`, sha256 7f63d21f…). **Clone state**: `.upstream/ovn-kubernetes` is left with
fix-a2.patch applied, uncommitted (`git diff` == `fix-a2.patch`), for reproducibility.

## Deployment notes (supersedes v1's deployment reference)
- The node signature policy rejects quay-prefixed mirror refs for Red Hat release payloads
  (A1 canary: `SignatureValidationFailed`). Use the **direct digest reference**
  `10.6.80.115:5000/openshift/ovnkube@sha256:22a6a6ad…`; the `openshift/release` mirror copy exists
  only so digest resolution works through registries.conf, and must NOT be what the DaemonSet
  references.
- Same CNO-pause procedure as the A1 deployment (ClusterVersion override unmanaged + scale CNO
  to 0, patch only the `ovnkube-controller` container image of the `ovnkube-node` DaemonSet,
  then roll back to the stock digest `sha256:0c1d0672…` and restore CNO).
- **Expected difference vs the A1 rollout**: no probe-reply regression — the companion
  allow-to-node ACL is provisioned in the same transaction as the stateless flip
  (companion-first is built in: both ACLs are attached atomically), so the CoreDNS crash-loop
  must not recur. Verify after rollout: per node nbdb shows BOTH
  `to-lport 1001 (ip4.src==<mgmtIP>) allow-stateless` and
  `from-lport 1001 (ip4.dst==<mgmtIP>) allow-stateless` on every node switch.
- Cluster deployment is a documented follow-up owned by the swarm-lead; **this build had no
  cluster access.**

Artifacts: `v2/{Containerfile, ovnkube, build.log, build-and-test.log, verification.txt,
push-ovnkube.log, push-release.log, digest-ovnkube.txt, digest-release.txt, verify-local.txt,
pull-verify.log, run-verify.log, inspect.log, testlogs/}` and `fix-a2.patch` (this directory).
v1/A1 artifacts above are kept unchanged for the record (`validation-build.patch`,
`../fix.md` §Application records).
