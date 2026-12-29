# PCTR-107793 — kcli replicator environment

A **2-node OVN replication environment** built with [kcli](https://github.com/karmab/kcli),
reproducing the PCTR-107793 datapath claim locally — including the
**cross-node geneve leg** the original single-node OpenShift run could not
exercise (`docs/replication-report.md` §3).

> **Claim:** high-rate pod-to-pod UDP makes every egress packet walk the OVS
> pipeline (`ovs_ct` conntrack+nat → `masked_flow_lookup` → geneve encap on
> cross-node → netfilter), all in softirq on a single CPU; that CPU saturates
> (high `%si`) while the app's reported CPU stays low → "drops at ~25 %
> reported CPU".

## Architecture

```mermaid
flowchart LR
    subgraph node1 ["pctr-node1 — central (192.168.126.11)"]
        direction TB
        podA["pod netns 10.128.1.5"] --- vethA["veth (MTU 1400)"] --- brint1["br-int (ovn-controller)"] --- lsA["ls-a 10.128.1.0/24"]
        daemons1["ovsdb-server · ovs-vswitchd · ovn-controller<br/>OVN NB+SB ovsdb-server · ovn-northd"]
    end
    subgraph node2 ["pctr-node2 — chassis (192.168.126.12)"]
        direction TB
        podB["pod netns 10.128.2.5"] --- vethB["veth (MTU 1400)"] --- brint2["br-int (ovn-controller)"] --- lsB["ls-b 10.128.2.0/24"]
        daemons2["ovsdb-server · ovs-vswitchd · ovn-controller"]
    end
    router["pctr-router — distributed L3<br/>10.128.1.1 / 10.128.2.1"]
    underlay[("underlay pctr-underlay<br/>192.168.126.0/24 · NAT")]
    lsA --- router --- lsB
    node1 -. geneve .- underlay
    underlay -. geneve .- node2
```

Per-packet path the claim exercises (every egress packet):

```mermaid
flowchart LR
    send["pod-a sendto()<br/>high-rate UDP"] --> ct["ovs_ct: conntrack+nat<br/>(stateful ACL zone)"]
    ct --> lookup["masked_flow_lookup<br/>~1.9 masks per packet"]
    lookup --> geneve["geneve encap<br/>cross-chassis, port 6081"]
    geneve --> decap["pod-b side: decap + ct"]
    decap --> deliver["netfilter → pod socket<br/>or RcvbufErrors drop"]
    send -.-> si["softirq on the sendto() CPU<br/>(high %si, app CPU stays low)"]
    ct -.-> si
    lookup -.-> si
    geneve -.-> si
```

* **Guests:** 2 × Rocky Linux 9.8 (GenericCloud, `5.14.0-*.el9_8` kernel) —
  4 vCPU / 8 GB each.
* **Components:** the exact OVN-Kubernetes image of the **OpenShift 4.20.52**
  release payload (`openvswitch3.5-3.5.2-72.el9fdp.5`,
  `ovn25.03-25.03.3-83.el9fdp`), run **stripped**: one privileged container
  per required daemon, no Kubernetes/ovnkube glue. Full sourcing and
  verification: [`component-provenance.md`](component-provenance.md).
* **Topology:** OVN-Kubernetes-shaped — one logical switch per node, a
  distributed logical router between them, stateful (`allow-related`) ACLs so
  every packet walks `ct → recirc → masked lookup`; cross-chassis traffic is
  geneve-encapsulated **and routed**, so the TTL fault/baseline knob is
  meaningful.
* **Pods:** a network namespace + veth into `br-int` per node — the same
  interface model as an OVN-K pod. `../traffic_gen.py` runs inside them.

## Files

| Path | Purpose |
|---|---|
| `setup.yml` | Ansible playbook: all hypervisor prerequisites (Step 0), idempotent |
| `capture-evidence-kcli.sh` | captures `../evidence-kcli/` in the `evidence-single/` section layout (fault + baseline) |
| [`../evidence-kcli/`](../evidence-kcli/) | paired 60 s window evidence for both profiles + `RESULTS.md` — **including the packet-drop analysis** |
| `findings.md` | **the replication findings** — claim-by-claim evidence, TTL result, comparison vs the OCP run |
| `plan/plan.yml` | the kcli plan: `pctr-underlay` network + `pctr-node1`/`pctr-node2` VMs, their files and first-boot commands |
| `plan/scripts/node-setup.sh` | per-node prep: packages, OVS kernel module, 4.20.52 image load, DBs, one systemd unit per daemon, OVN integration IDs |
| `plan/scripts/ovn-topology.sh` | logical fabric on the central node: switches, router, pod ports, stateful ACLs (waits for both chassis) |
| `plan/scripts/pod-setup.sh` | the "pod": netns + veth into `br-int` bound to an OVN logical port |
| `ovnkube-image-prep.sh` | pulls the pinned 4.20.52 `ovn-kubernetes` image and saves `artifacts/ovnkube-4.20.52.tar` |
| `deploy.sh` | end-to-end deployment (steps 1–6 below) |
| `run-replication.sh` | runs a load profile and collects evidence into `evidence-vm-<profile>/` |
| `summarize.py` | turns the snapshots into per-CPU/dpctl/SNMP deltas (`summary.txt`) |
| `teardown.sh` | deletes the plan and network |
| `artifacts/` | image tarballs (gitignored) |

## Step-by-step

### Step 0 — prerequisites (kcli hypervisor)

**Automated (recommended):** the prerequisite playbook does all of this,
idempotently, from this directory:

```bash
sudo dnf install -y ansible-core        # one-time bootstrap
ansible-playbook setup.yml              # from kcli-replicator/
```

It installs KVM/libvirt + kcli (copr), verifies hardware (VT, CPUs, RAM,
pool space), ensures an SSH keypair for the invoking user (kcli injects it
into the VMs), downloads the sha256-verified Rocky 9.8 image into the
libvirt `default` pool as `rocky98.qcow2`, fetches the pinned OpenShift
4.20.52 `ovn-kubernetes` artifact via `ovnkube-image-prep.sh`, assembles
`plan/files/`, and checks egress to `dl.rockylinux.org` and `quay.io`.

Manual equivalent:

* kcli (any recent build), libvirt, ~10 GB disk and 4 vCPU / 8 GB RAM free per VM.
* The Rocky 9.8 cloud image in the `default` pool as **`rocky98.qcow2`**:
  ```bash
  curl -L -o /var/lib/libvirt/images/rocky98.qcow2 \
    https://dl.rockylinux.org/vault/rocky/9.8/images/x86_64/Rocky-9-GenericCloud-Base-9.8-20260525.0.x86_64.qcow2
  # sha256 92c206cc6f790c61583247eefe87890f8828420662c17cacf247cec78ab4eec8
  ```
  (the pool directory is wherever `virsh pool-dumpxml default` points —
  `virsh pool-refresh default` after placing the file)
* egress to `quay.io` (public, anonymous) for the artifact fetch.

### Step 1 — fetch the OpenShift 4.20.52 components

```bash
kcli-replicator/ovnkube-image-prep.sh
```
Pulls `ovn-kubernetes` from the pinned 4.20.52 payload digest and writes
`artifacts/ovnkube-4.20.52.tar` (warns if Red Hat respins the payload).

### Step 2 — deploy the plan (2 VMs)

```bash
kcli-replicator/deploy.sh
```
1. verifies the image artifact and assembles `plan/files/`,
2. serves `artifacts/` over HTTP on the underlay gateway (opens firewalld
   port 8000 in the bridge zone for the duration, closes it after),
3. `kcli create plan -f plan/plan.yml pctr107793` — creates the network and
   both VMs; on first boot each node runs `node-setup.sh` (packages, OVS
   kernel module, image load, databases, daemon containers),
4. waits for `/root/.pctr-ready` on both nodes,
5. programs the OVN topology and creates the pod namespaces,
6. verifies pod-to-pod UDP through the geneve tunnel.

Expected final line: `== environment ready ==`.
SSH access: `ssh root@192.168.126.11` / `.12` (the kcli user's key is
installed for root by `node-setup.sh`).

### Step 3 — sanity-check the fabric (optional)

```bash
ssh root@192.168.126.11 podman ps                 # 6 daemon containers on the central node
ssh root@192.168.126.12 podman ps                 # 3 on the chassis
ssh root@192.168.126.11 "podman run --rm --net=host --entrypoint /usr/bin/ovn-sbctl localhost/ovnkube:4.20.52 --db=tcp:127.0.0.1:6642 show"   # 2 chassis, 2 encaps (geneve)
```

### Step 4 — run the replication profiles

```bash
kcli-replicator/run-replication.sh single      # TTL=255 fault: concentrated single-CPU saturation
kcli-replicator/run-replication.sh baseline    # TTL=64: the megaflow comparison
```
Each run: server on `node2`'s pod, pinned single-thread unpaced sender on
`node1`'s pod, 10 s warm-up, paired 60 s snapshots on both nodes
(`/proc/softirqs`, `/proc/stat`, `ovs-dpctl show` + `dump-flows`, per-netns
`/proc/net/snmp`, `top`, sender CPU accounting), then `summarize.py`.

### Step 5 — read the evidence

* `evidence-vm-<profile>/summary.txt` — per-CPU NET_RX and `%si` deltas,
  dpctl lookups/masks-per-lookup/upcalls, UDP `InDatagrams` vs
  `RcvbufErrors`.
* `evidence-vm-<profile>/node1.dump-flows` — the megaflows themselves: the
  `ct(zone=…)` actions, the geneve output (`tnl_port`) on the sender side,
  and the **TTL wildcard difference between the `single` (255) and
  `baseline` (64) runs** on the routed path.
* Raw snapshots are kept alongside for the report.

### Step 6 — teardown

```bash
kcli-replicator/teardown.sh
```

## Fidelity notes

* Components are **exactly** the ones OpenShift 4.20.52 ships (see
  [`component-provenance.md`](component-provenance.md)); deployment is
  stripped to the required daemons, same model as the ovnkube pod.
  The ovn-kubernetes image has an `ENTRYPOINT` (`ovnkube.sh`), so every
  `podman run` in these scripts overrides `--entrypoint` explicitly.
* Kernel datapath runs the Rocky 9.8 `5.14.0-*.el9_8` OVS module (an OCP
  node runs RHCOS's kernel) — userspace/OVN versions are identical; the
  pipeline stages under test are the same.
* Overlay MTU 1400, geneve port 6081, per-node /24 — OVN-K defaults.
