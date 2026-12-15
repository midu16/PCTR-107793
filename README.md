# PCTR-107793 — Generic replicator (OpenShift / OVN-K)

Reproduces, on any OpenShift cluster with OVN-Kubernetes (the default), the
pod-to-pod datapath behaviour that causes the VGF throughput regression:

**High-rate pod-to-pod UDP → every egress packet walks the OVS pipeline
(`ovs_ct` conntrack+nat → `masked_flow_lookup` → geneve encap on cross-node →
netfilter), all in softirq on a single CPU. That CPU saturates (high `%si`)
while the container's reported CPU stays low → the "drops at ~25% reported
CPU" symptom.**

The VGF's `TTL=255` self-written IP header (confirmed: 99.9% of its replies)
puts the flow in its own OVN megaflow and deepens the mask walk. This
replicator toggles that with the `TTL` knob.

## What runs

| Component | Role | SCC |
|---|---|---|
| `pctr-server` (Deployment + headless Service) | binds UDP/5000, replies with forced TTL | `restricted` (default) |
| `pctr-sender` (Deployment, N replicas) | blasts UDP/5000 from many source ports (fan-in) | `restricted` (default) |
| `pctr-node-tracer` (DaemonSet, optional) | per-CPU `%softirq` + NET_RX/NET_TX rates from `/proc` | needs `hostPID`/`privileged` |

Senders target the **headless** server service → DNS returns the **pod IP** →
traffic is pod-to-pod through the OVN datapath (not a service VIP/SNAT path).

## Build & deploy

```bash
./repro.sh build quay.io/YOUR_ORG        # build + push, bakes registry into manifests
./repro.sh deploy                        # ns + config + server + senders
./repro.sh tracer                        # optional: node probe (grant hostPID/privileged SCC first)
```

## Run the two conditions

```bash
./repro.sh fault       # TTL=255  (the VGF behaviour)
# ... let it run ~2 min ...
./collect.sh           # capture per-CPU %softirq, perf top, throughput

./repro.sh baseline    # TTL=64   (common megaflow)
# ... let it run ~2 min ...
./collect.sh fault-run/  # (or another outdir)
```

## What to look for (the signature)

While the senders run, on the node(s) hosting the pods:

- **One CPU with a large `%softirq`** (e.g. 40-70%) while the rest are ~0
  (from `tracer.csv` / `top`), **but the pod's container CPU is far lower**.
- `perf top` (if available) shows `masked_flow_lookup`, `nft_do_chain`,
  `__nf_conntrack_find_get`, `nf_hook_slow` — the OVN/OVS + netfilter cost.
- `NET_RX`/`NET_TX` softirq rates concentrated on that one CPU.

The `fault` (TTL=255) run should show **equal or worse** single-CPU softirq
pressure than `baseline` (TTL=64), because the flow sits in its own megaflow.
Cross-node placement (senders spread across nodes) adds the geneve-encap cost;
same-node still shows the OVS/conntrack mask-walk cost.

## Tuning the load

`20-configmap.yaml`:
- `RATE_PPS` — packets/sec per sender pod (raise to saturate the target CPU).
- `SRC_PORT_COUNT` — source ports per pod (fan-in → conntrack entries).
- `SEND_THREADS` — worker threads per pod for PPS headroom (Python is
  single-core-bound; raise this or the sender replica count for more PPS).
- `40-sender.yaml` `replicas` — number of sender pods (distinct source IPs).

## Notes / limitations

- Python `sendto` tops out ~50-100k pps per thread; scale PPS via
  `SEND_THREADS` and sender replicas, not by editing code.
- For full geneve-encap reproduction you need ≥2 worker nodes (cross-node
  traffic). On a single node you still reproduce the OVS/conntrack mask-walk
  cost, just without the encap.
- `TTL` via plain `IP_TTL` (default, `RAW=0`) is capability-free. Set `RAW=1`
  for the faithful `IP_HDRINCL` raw-socket path (requires NET_RAW / privileged
  SCC); the resulting TTL field — and therefore the OVN megaflow split — is the
  same either way.
- The node tracer reads only `/proc` (no perf required). `collect.sh` also
  tries a `perf top` via `oc debug node/...` when perf is available.

## Files

- `traffic_gen.py` — server/sender
- `node_tracer.py` — /proc softirq probe
- `Dockerfile` — UBI9 + python3
- `10-namespace.yaml`, `20-configmap.yaml`, `30-server.yaml`, `40-sender.yaml`, `50-node-tracer.yaml`
- `repro.sh` — build/deploy/fault/baseline/clean
- `collect.sh` — evidence capture