#!/usr/bin/env bash
# PCTR-107793 — fetch the exact ovn-kubernetes components shipped by
# OpenShift 4.20.52 and stage them for offline deployment into the kcli VMs.
#
# Run on the kcli hypervisor (needs podman + quay.io egress):
#   kcli-ovn/ovnkube-image-prep.sh
#
# Produces: kcli-ovn/artifacts/ovnkube-4.20.52.tar (podman-load-ready)
set -euo pipefail

OCP_RELEASE="4.20.52"
# Pins from https://mirror.openshift.com/pub/openshift-v4/clients/ocp/4.20.52/release.txt
OCP_PAYLOAD_SHA="sha256:bcb2d5b52e6275c39a60670a7f7e749e70822057081f7ca6e1e560eac91f798c"
OVNKUBE_IMAGE="quay.io/openshift-release-dev/ocp-v4.0-art-dev@sha256:923019f06b82ef5a96b189a6159fe49b4a5a0d0595f75a7212b571fa540dc90f"

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="$REPO_DIR/kcli-ovn/artifacts"
mkdir -p "$OUT"

# Warn if Red Hat respins 4.20.52 to a different payload digest.
RELEASE_TXT_URL="https://mirror.openshift.com/pub/openshift-v4/clients/ocp/${OCP_RELEASE}/release.txt"
if ACTUAL_PAYLOAD="$(curl -sf "$RELEASE_TXT_URL" | grep -m1 '^Pull From:' | awk '{print $NF}')"; then
    if [ "$ACTUAL_PAYLOAD" != "quay.io/openshift-release-dev/ocp-release@${OCP_PAYLOAD_SHA}" ]; then
        echo "WARN: payload for ${OCP_RELEASE} changed upstream:" >&2
        echo "  pinned:   ...ocp-release@${OCP_PAYLOAD_SHA}" >&2
        echo "  upstream: ${ACTUAL_PAYLOAD}" >&2
        echo "  Update the pins here and in component-provenance.md." >&2
    fi
else
    echo "WARN: could not fetch ${RELEASE_TXT_URL} to verify the payload pin." >&2
fi

sudo podman pull "$OVNKUBE_IMAGE"
sudo podman tag "$OVNKUBE_IMAGE" "localhost/ovnkube:${OCP_RELEASE}"
sudo podman save -o "$OUT/ovnkube-${OCP_RELEASE}.tar" "localhost/ovnkube:${OCP_RELEASE}"
sudo chown "$(id -u):$(id -g)" "$OUT/ovnkube-${OCP_RELEASE}.tar"
echo "saved $OUT/ovnkube-${OCP_RELEASE}.tar"
