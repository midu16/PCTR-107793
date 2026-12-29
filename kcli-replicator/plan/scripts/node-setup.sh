#!/usr/bin/env bash
# PCTR-107793 — per-node stack bring-up (runs in the VM as root on first
# boot, invoked by the kcli plan).
#
# Usage: node-setup.sh <central|chassis> <my_ip> <peer_ip> <gateway> <http_repo> <version>
#
# Brings up the OpenShift 4.20.52 OVN-Kubernetes components as privileged
# containers driving the guest kernel's OVS module:
#   central: ovsdb(conf) + ovsdb(NB) + ovsdb(SB) + ovn-northd + ovs-vswitchd + ovn-controller
#   chassis: ovsdb(conf) + ovs-vswitchd + ovn-controller
#
# NOTE: the ovn-kubernetes image has an ENTRYPOINT (ovnkube.sh), so every
# podman invocation MUST override --entrypoint with the daemon binary.
#
# Containers also run --privileged: with SELinux enforcing, the container
# domain cannot write the root-owned runtime volumes otherwise — and the
# ovnkube pod on an OpenShift node is privileged as well.
set -euo pipefail

ROLE=$1; MY_IP=$2; PEER_IP=$3; GW=$4; REPO=$5; VER=$6
IMG="localhost/ovnkube:${VER}"
CENTRAL=0; [ "$ROLE" = central ] && CENTRAL=1
LOG=/var/log/pctr-setup.log
exec > >(tee -a "$LOG") 2>&1
log(){ echo "[node-setup $(date +%T)] $*"; }

log "role=$ROLE my_ip=$MY_IP peer=$PEER_IP gw=$GW repo=$REPO img=$IMG"

# --- deterministic root ssh for the orchestration scripts ---------------
mkdir -p /root/.ssh && chmod 700 /root/.ssh
for f in /home/*/.ssh/authorized_keys; do
  [ -f "$f" ] && cat "$f" >> /root/.ssh/authorized_keys
done
chmod 600 /root/.ssh/authorized_keys
sed -i 's/^#\?PermitRootLogin.*/PermitRootLogin prohibit-password/' /etc/ssh/sshd_config
systemctl restart sshd 2>/dev/null || systemctl restart sshd.service

# --- base packages ------------------------------------------------------
dnf -y -q install podman iproute >/dev/null 2>&1 || dnf -y install podman iproute
systemctl disable --now firewalld 2>/dev/null || true

# --- OVS kernel module (ships inside the el9 kernel) --------------------
modprobe openvswitch
echo openvswitch > /etc/modules-load.d/openvswitch.conf
lsmod | grep -q '^openvswitch' || { log "FATAL: openvswitch kernel module unavailable"; exit 1; }

# --- the exact OpenShift 4.20.52 ovn-kubernetes image -------------------
log "fetching image from $REPO/ovnkube-$VER.tar"
curl -sfL -o /root/ovnkube-$VER.tar "$REPO/ovnkube-$VER.tar"
podman load -qi /root/ovnkube-$VER.tar
rm -f /root/ovnkube-$VER.tar
podman run --rm --entrypoint /usr/bin/ovs-vsctl "$IMG" --version >/dev/null 2>&1 \
  || { log "FATAL: image sanity check failed (entrypoint/binary problem)"; exit 1; }

# --- runtime dirs shared between containers and the host ----------------
mkdir -p /var/lib/openvswitch /run/openvswitch /var/log/openvswitch

# helper: one-shot command inside the 4.20.52 image, sharing runtime dirs.
# $1 = absolute entrypoint binary, rest = its arguments.
helper(){ local ep="$1"; shift; podman run --rm --privileged --net=host --entrypoint "$ep" \
  -v /var/lib/openvswitch:/var/lib/openvswitch \
  -v /run/openvswitch:/run/openvswitch \
  -v /var/log/openvswitch:/var/log/openvswitch \
  "$IMG" "$@"; }

# --- databases (idempotent) ---------------------------------------------
if [ ! -f /var/lib/openvswitch/conf.db ]; then
  helper /usr/bin/ovsdb-tool create /var/lib/openvswitch/conf.db /usr/share/openvswitch/vswitch.ovsschema
fi
if [ "$CENTRAL" = 1 ]; then
  [ -f /var/lib/openvswitch/ovnnb_db.db ] || helper /usr/bin/ovsdb-tool create /var/lib/openvswitch/ovnnb_db.db /usr/share/ovn/ovn-nb.ovsschema
  [ -f /var/lib/openvswitch/ovnsb_db.db ] || helper /usr/bin/ovsdb-tool create /var/lib/openvswitch/ovnsb_db.db /usr/share/ovn/ovn-sb.ovsschema
fi

# --- systemd units: one container per daemon ----------------------------
VOLS="-v /var/lib/openvswitch:/var/lib/openvswitch -v /run/openvswitch:/run/openvswitch -v /var/log/openvswitch:/var/log/openvswitch"

cat > /etc/systemd/system/pctr-ovsdb.service <<UNIT
[Unit]
Description=PCTR ovsdb-server (Open_vSwitch conf.db)
After=network.target
[Service]
ExecStart=/usr/bin/podman run --rm --name pctr-ovsdb --privileged --net=host --entrypoint /usr/sbin/ovsdb-server $VOLS $IMG /var/lib/openvswitch/conf.db --remote=punix:/run/openvswitch/db.sock --remote=db:Open_vSwitch,Open_vSwitch,manager_options --monitor --verbose=console:info
Restart=on-failure
[Install]
WantedBy=multi-user.target
UNIT

cat > /etc/systemd/system/pctr-ovsvswitchd.service <<UNIT
[Unit]
Description=PCTR ovs-vswitchd (kernel datapath)
After=pctr-ovsdb.service
[Service]
ExecStart=/usr/bin/podman run --rm --name pctr-ovs --privileged --net=host --entrypoint /usr/sbin/ovs-vswitchd $VOLS $IMG unix:/run/openvswitch/db.sock --verbose=console:info
Restart=on-failure
[Install]
WantedBy=multi-user.target
UNIT

cat > /etc/systemd/system/pctr-ovncontroller.service <<UNIT
[Unit]
Description=PCTR ovn-controller
After=pctr-ovsvswitchd.service
[Service]
ExecStart=/usr/bin/podman run --rm --name pctr-ovncontroller --privileged --net=host --entrypoint /usr/bin/ovn-controller $VOLS $IMG unix:/run/openvswitch/db.sock --verbose=console:info
Restart=on-failure
[Install]
WantedBy=multi-user.target
UNIT

if [ "$CENTRAL" = 1 ]; then
cat > /etc/systemd/system/pctr-ovnnb.service <<UNIT
[Unit]
Description=PCTR ovsdb-server (OVN Northbound)
After=network.target
[Service]
ExecStart=/usr/bin/podman run --rm --name pctr-ovnnb --privileged --net=host --entrypoint /usr/sbin/ovsdb-server $VOLS $IMG /var/lib/openvswitch/ovnnb_db.db --remote=punix:/run/openvswitch/ovnnb_db.sock --remote=ptcp:6641 --monitor --verbose=console:info
Restart=on-failure
[Install]
WantedBy=multi-user.target
UNIT

cat > /etc/systemd/system/pctr-ovnsb.service <<UNIT
[Unit]
Description=PCTR ovsdb-server (OVN Southbound)
After=network.target
[Service]
ExecStart=/usr/bin/podman run --rm --name pctr-ovnsb --privileged --net=host --entrypoint /usr/sbin/ovsdb-server $VOLS $IMG /var/lib/openvswitch/ovnsb_db.db --remote=punix:/run/openvswitch/ovnsb_db.sock --remote=ptcp:6642 --monitor --verbose=console:info
Restart=on-failure
[Install]
WantedBy=multi-user.target
UNIT

cat > /etc/systemd/system/pctr-ovnnorthd.service <<UNIT
[Unit]
Description=PCTR ovn-northd
After=pctr-ovnnb.service pctr-ovnsb.service
[Service]
ExecStart=/usr/bin/podman run --rm --name pctr-ovnnorthd --privileged --net=host --entrypoint /usr/bin/ovn-northd $VOLS $IMG --ovnnb-db=unix:/run/openvswitch/ovnnb_db.sock --ovnsb-db=unix:/run/openvswitch/ovnsb_db.sock --verbose=console:info
Restart=on-failure
[Install]
WantedBy=multi-user.target
UNIT
fi

# --- start sequence -----------------------------------------------------
systemctl daemon-reload
systemctl enable --now pctr-ovsdb
for i in $(seq 1 30); do [ -S /run/openvswitch/db.sock ] && break; sleep 1; done
helper /usr/bin/ovs-vsctl --no-wait init
systemctl enable --now pctr-ovsvswitchd
for i in $(seq 1 30); do helper /usr/bin/ovs-vsctl show >/dev/null 2>&1 && break; sleep 1; done
helper /usr/bin/ovs-vsctl show >/dev/null || { log "FATAL: ovs-vswitchd not responding"; exit 1; }

# OVN integration config, read by ovn-controller from the local OVS DB
if [ "$CENTRAL" = 1 ]; then SB="tcp:${MY_IP}:6642"; else SB="tcp:${PEER_IP}:6642"; fi
SYSID=$(helper /usr/bin/ovs-vsctl --if-exists get Open_vSwitch . external_ids:system-id | tr -d '"')
[ -n "${SYSID:-}" ] || SYSID=$(cat /proc/sys/kernel/random/uuid)
helper /usr/bin/ovs-vsctl set Open_vSwitch . \
  external-ids:system-id="$SYSID" \
  external-ids:ovn-remote="$SB" \
  external-ids:ovn-encap-ip="$MY_IP" \
  external-ids:ovn-encap-type=geneve

if [ "$CENTRAL" = 1 ]; then
  systemctl enable --now pctr-ovnnb pctr-ovnsb
  for i in $(seq 1 30); do
    (exec 3<>/dev/tcp/127.0.0.1/6641) 2>/dev/null && { exec 3<&- 3>&-; break; }
    sleep 1
  done
  systemctl enable --now pctr-ovnnorthd
fi
systemctl enable --now pctr-ovncontroller

# wait for br-int (created by ovn-controller)
for i in $(seq 1 60); do helper /usr/bin/ovs-vsctl br-exists br-int && break; sleep 2; done
helper /usr/bin/ovs-vsctl br-exists br-int || { log "FATAL: br-int never appeared (ovn-controller)"; exit 1; }

# the ready marker only gets set if every daemon unit is actually running
ACTIVE="pctr-ovsdb pctr-ovsvswitchd pctr-ovncontroller"
[ "$CENTRAL" = 1 ] && ACTIVE="pctr-ovsdb pctr-ovnnb pctr-ovnsb pctr-ovnnorthd pctr-ovsvswitchd pctr-ovncontroller"
systemctl is-active --quiet $ACTIVE || { log "FATAL: daemon units not active: $(systemctl is-active $ACTIVE | tr '\n' ' ')"; exit 1; }

touch /root/.pctr-ready
log "node ready (role=$ROLE)"
