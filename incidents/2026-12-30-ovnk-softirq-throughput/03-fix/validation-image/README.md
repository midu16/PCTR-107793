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
