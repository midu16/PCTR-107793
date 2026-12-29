#!/usr/bin/env python3
"""
Generic replicator for PCTR-107793.

Reproduces the OpenShift/OVN-K pod-to-pod datapath behaviour: high-rate UDP
where every egress packet walks the OVS pipeline (ovs_ct conntrack+nat ->
masked_flow_lookup -> geneve encap on cross-node -> netfilter), all in softirq
on a single CPU. That CPU saturates (high %si) while the container's reported
CPU stays low -> the "drops at ~25% reported CPU" symptom.

Roles (set MODE):
  server : bind UDP/LISTEN_PORT; reply to every sender. The reply TTL is forced
           to TTL so we can reproduce the app's self-written IP header with
           TTL=255 (which puts the flow in its own OVN megaflow). Default uses
           a plain UDP socket + IP_TTL (no special capabilities, works under the
           'restricted' SCC). Set RAW=1 to use an IP_HDRINCL raw socket instead
           (faithful to the VGF; requires the 'privileged' SCC / NET_RAW).
  sender : blast UDP/LISTEN_PORT at TARGET from SRC_PORT_COUNT distinct source
           ports (fan-in) at RATE_PPS, creating many UDP conversations /
           conntrack entries.

TTL knob (the fault vs baseline switch):
  TTL=255 -> FAULT    (own megaflow, deeper mask walk, higher per-packet cost)
  TTL=64  -> BASELINE (shares the common megaflow)
"""
import os
import socket
import struct
import time
import signal
import threading

MODE = os.getenv("MODE", "server")
LISTEN_PORT = int(os.getenv("LISTEN_PORT", "5000"))
TTL = int(os.getenv("TTL", "255"))          # 255 = fault, 64 = baseline
PKT_SIZE = int(os.getenv("PKT_SIZE", "1200"))  # keep < 8914 (avoid PMTUD upcall)
TARGET = os.getenv("TARGET", "")              # sender target (headless svc DNS or IP)
RAW = os.getenv("RAW", "0") == "1"            # 1 = IP_HDRINCL raw socket path
MY_IP = os.getenv("MY_IP", "0.0.0.0")
SRC_PORT_BASE = int(os.getenv("SRC_PORT_BASE", "30000"))
SRC_PORT_COUNT = int(os.getenv("SRC_PORT_COUNT", "21"))
RATE_PPS = float(os.getenv("RATE_PPS", "50000"))
SEND_THREADS = int(os.getenv("SEND_THREADS", "1"))
DURATION = int(os.getenv("DURATION", "0"))    # 0 = run forever
PIN = os.getenv("PIN", "0") == "1"            # 1 = pin to the current CPU: keeps the
                                              # softirq for our egress on ONE CPU so the
                                              # single-CPU %si signature is stable

_running = True
def _stop(signum, frame):
    global _running
    _running = False
signal.signal(signal.SIGTERM, _stop)
signal.signal(signal.SIGINT, _stop)


def pin_to_current_cpu():
    """Pin the process to the CPU it is currently running on.

    Per-packet OVS processing for our egress runs in NET_RX softirq on the
    CPU that executed sendto(). Left unpinned, the scheduler migrates the
    thread and the softirq load wanders across CPUs; pinning keeps it on
    one CPU so the saturation signature is stable and visible.
    """
    try:
        with open("/proc/self/stat") as f:
            parts = f.read().split()
        cpu = int(parts[38])           # field 39 (0-indexed 38) = last CPU
        os.sched_setaffinity(0, {cpu})
        print(f"pinned to CPU {cpu}", flush=True)
    except (OSError, ValueError, IndexError) as e:
        print(f"pin failed: {e}", flush=True)


def resolve(host):
    if not host:
        return "127.0.0.1"
    try:
        return socket.gethostbyname(host)
    except OSError:
        return host


# ---------------------------------------------------------------------------
# server
# ---------------------------------------------------------------------------
def build_ip_header(src, dst, ttl, total_len):
    return struct.pack("!BBHHHBBH4s4s",
                       (4 << 4) + 5, 0, total_len, 0x5321, 0,
                       ttl, socket.IPPROTO_UDP, 0,
                       socket.inet_aton(src), socket.inet_aton(dst))


def run_server():
    if PIN:
        pin_to_current_cpu()
    if RAW:
        # Faithful path: app writes its own IP header -> controls TTL exactly.
        raw = socket.socket(socket.AF_INET, socket.SOCK_RAW, socket.IPPROTO_RAW)
        raw.setsockopt(socket.IPPROTO_IP, socket.IP_HDRINCL, 1)
        recv = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        recv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        recv.bind(("0.0.0.0", LISTEN_PORT))
        local = MY_IP or "0.0.0.0"
        print(f"[server] RAW IP_HDRINCL listening UDP/{LISTEN_PORT} TTL={TTL}", flush=True)
        total_len = 20 + 8 + PKT_SIZE
        n = 0
        while _running:
            try:
                recv.settimeout(1.0)
                data, addr = recv.recvfrom(65535)
            except socket.timeout:
                continue
            except OSError:
                break
            payload = data[:PKT_SIZE]
            uh = struct.pack("!HHHH", LISTEN_PORT, addr[1], 8 + len(payload), 0)
            ih = build_ip_header(local, addr[0], TTL, 20 + 8 + len(payload))
            try:
                raw.sendto(ih + uh + payload, (addr[0], 0))
            except OSError as e:
                print(f"[server] raw sendto failed: {e}", flush=True)
            n += 1
            if n % 100000 == 0:
                print(f"[server] replied {n}", flush=True)
        print(f"[server] done, replied {n}", flush=True)
        return

    # Default path: plain UDP socket + IP_TTL (no capabilities required).
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    if TTL != 64:
        s.setsockopt(socket.IPPROTO_IP, socket.IP_TTL, TTL)
    s.bind(("0.0.0.0", LISTEN_PORT))
    print(f"[server] listening UDP/{LISTEN_PORT} TTL={TTL} (IP_TTL, non-raw)", flush=True)
    payload = b"X" * PKT_SIZE
    n = 0
    stop_at = time.time() + DURATION if DURATION else 0
    while _running and (DURATION == 0 or time.time() < stop_at):
        try:
            s.settimeout(1.0)
            data, addr = s.recvfrom(65535)
            s.sendto(payload, addr)
            n += 1
        except socket.timeout:
            continue
        except OSError:
            break
        if n % 100000 == 0:
            print(f"[server] replied {n}", flush=True)
    print(f"[server] done, replied {n}", flush=True)


# ---------------------------------------------------------------------------
# sender
# ---------------------------------------------------------------------------
def _send_worker(socks, dst, target_rate, stop_at):
    i = 0
    n = 0
    per = 1.0 / target_rate if target_rate > 0 else 0
    while _running and (DURATION == 0 or time.time() < stop_at):
        sk = socks[i % len(socks)]
        i += 1
        try:
            sk.sendto(PAYLOAD, dst)
            n += 1
            if per > 0:
                time.sleep(per)
        except OSError:
            break
    return n


PAYLOAD = b"X" * PKT_SIZE


def run_sender():
    if PIN:
        pin_to_current_cpu()
    # If TARGET is a bare service name, expand to a cluster FQDN using the
    # pod's own namespace (namespace-portable via the downward API).
    ns = os.getenv("NAMESPACE", "")
    target = TARGET
    if target and "." not in target and ns:
        target = f"{target}.{ns}.svc.cluster.local"
    dst = (resolve(target), LISTEN_PORT)
    socks = []
    for p in range(SRC_PORT_BASE, SRC_PORT_BASE + SRC_PORT_COUNT):
        try:
            sk = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            sk.bind(("0.0.0.0", p))
            socks.append(sk)
        except OSError:
            pass
    if not socks:
        sk = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        socks.append(sk)
    print(f"[sender] -> {dst} ports {SRC_PORT_COUNT} threads {SEND_THREADS} "
          f"rate {('%g pps' % RATE_PPS) if RATE_PPS > 0 else 'UNLIMITED'} "
          f"pkt {PKT_SIZE}B", flush=True)
    stop_at = time.time() + DURATION if DURATION else 0
    per_thread = RATE_PPS / SEND_THREADS
    counts = []
    cnt_lock = threading.Lock()

    def worker():
        c = _send_worker(socks, dst, per_thread, stop_at)
        with cnt_lock:
            counts.append(c)

    ths = [threading.Thread(target=worker, daemon=True) for _ in range(max(1, SEND_THREADS))]
    t0 = time.time()
    for t in ths:
        t.start()
    for t in ths:
        t.join()
    total = sum(counts)
    dt = max(time.time() - t0, 1e-6)
    print(f"[sender] sent {total} in {dt:.1f}s = {total/dt:.0f} pps", flush=True)


if __name__ == "__main__":
    if MODE == "sender":
        run_sender()
    else:
        run_server()
