# PCTR-107793 — kcli/OVN replication: component provenance

**Branch:** `kcli-ovn-rhel98-replication`
**Requirement:** every OVN/OVS component in the replication environment is
either *stripped* (minimal, only what the datapath needs) or *comes from the
OpenShift 4.20.z release*. This document records exactly which components
the environment runs, where each one came from, and how that was verified.

## Target OpenShift release

The latest 4.20.z at the time of writing is **4.20.52**, per
<https://mirror.openshift.com/pub/openshift-v4/clients/ocp/4.20.52/release.txt>.

| Item | Value |
|---|---|
| Release | **4.20.52** |
| Release payload | `quay.io/openshift-release-dev/ocp-release@sha256:bcb2d5b52e6275c39a60670a7f7e749e70822057081f7ca6e1e560eac91f798c` |
| ovn-kubernetes image | `quay.io/openshift-release-dev/ocp-v4.0-art-dev@sha256:923019f06b82ef5a96b189a6159fe49b4a5a0d0595f75a7212b571fa540dc90f` |
| ovn-kubernetes source | <https://github.com/openshift/ovn-kubernetes> @ `1d4c8a3a44795f93351b9e58ee15ff048faa08bf` |

The payload and image digests were both read from the official `release.txt`
("Pull From" and the "Release Metadata" component list), then pulled
anonymously from the public `quay.io/openshift-release-dev` repositories and
verified. `ovnkube-image-prep.sh` reproduces this fetch and warns if Red Hat
respins 4.20.52 to a different payload digest.

## Components inside the 4.20.52 ovn-kubernetes image

`rpm -qa` inside the pulled image (this is the userspace that OpenShift
4.20.52 deploys on every cluster node running OVN-Kubernetes):

```
openvswitch-selinux-extra-policy-1.0-39.el9fdp.noarch
openvswitch3.5-3.5.2-72.el9fdp.5.x86_64
openvswitch3.5-devel-3.5.2-72.el9fdp.5.x86_64
openvswitch3.5-ipsec-3.5.2-72.el9fdp.5.x86_64
python3-openvswitch3.5-3.5.2-72.el9fdp.5.x86_64
ovn25.03-25.03.3-83.el9fdp.x86_64
ovn25.03-central-25.03.3-83.el9fdp.x86_64
ovn25.03-host-25.03.3-83.el9fdp.x86_64
ovn25.03-vtep-25.03.3-83.el9fdp.x86_64
```

Runtime version strings:

```
ovs-vswitchd (Open vSwitch) 3.5.2-72.el9fdp.5
ovn-nbctl 25.03.4-83.el9fdp
```

Every daemon and tool the replication needs was verified present in the
image (`command -v` inside the image):

| Role | Binaries |
|---|---|
| Central (node1 only) | `ovsdb-server`, `ovn-northd` |
| Chassis (both nodes) | `ovs-vswitchd`, `ovn-controller` |
| Tools/evidence | `ovs-vsctl`, `ovs-dpctl`, `ovs-appctl`, `ovs-ofctl`, `ovn-nbctl`, `ovn-sbctl` |

## How the components are deployed ("stripped")

Each VM runs the 4.20.52 image as **privileged, host-networked containers** —
the same deployment model as a real OVN-Kubernetes node (the ovnkube pod
runs these daemons in containers against the node kernel). We deliberately
run **only the daemons above**: no `ovnkube` glue, no Kubernetes API, no
extra OVS/OVN subpackages (`ipsec`, `vtep`, `devel`, SELinux extra policy are
present in the image but unused). The OVS **kernel module** comes from the
guest kernel itself (`modprobe openvswitch`, built into the el9 kernel).

## Guest OS

2 × **Rocky Linux 9.8** (GenericCloud) — the subscription-free rebuild of
RHEL 9.8 used throughout this lab (same user-space ABI, same
`5.14.0-*.el9_8` kernel line).

| Item | Value |
|---|---|
| Image | `Rocky-9-GenericCloud-Base-9.8-20260525.0.x86_64.qcow2` |
| Source | <https://dl.rockylinux.org/vault/rocky/9.8/images/x86_64/> |
| Size | 645,988,352 bytes |
| SHA-256 | `92c206cc6f790c61583247eefe87890f8828420662c17cacf247cec78ab4eec8` |

## Known deltas vs a real OCP 4.20.52 node

- **Kernel datapath version**: the VMs run the Rocky 9.8 `5.14.0-*.el9_8`
  kernel; an OCP 4.20.52 node runs the RHCOS kernel. The OVS *userspace*
  (3.5.2-72.el9fdp.5) and *OVN* (25.03.3-83.el9fdp) components are identical
  to 4.20.52; the in-kernel OVS module differs in version. The pipeline
  stages under test (`ct` conntrack+nat → `masked_flow_lookup` → geneve
  encap → netfilter in softirq) are the same in both.
- **No ovnkube control loop**: logical topology (per-node logical switch +
  distributed cluster router + stateful ACLs + geneve between chassis) is
  programmed directly with `ovn-nbctl` to mirror what ovnkube programs for
  pod traffic.
- Scale (vCPUs, MTU 1400 overlay as in OVN-K defaults, single cluster router)
  is matched to the lab, not to a production node.
