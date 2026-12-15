#!/usr/bin/env bash
# PCTR-107793 generic replicator driver.
#
#   ./repro.sh build   REGISTRY          # build + push the image
#   ./repro.sh deploy                     # apply ns + config + server + senders
#   ./repro.sh tracer                     # apply the optional node tracer (needs hostPID/privileged SCC)
#   ./repro.sh fault                      # TTL=255 (the VGF behaviour)
#   ./repro.sh baseline                   # TTL=64  (common megaflow)
#   ./repro.sh clean                      # delete the namespace
#
# Example:
#   ./repro.sh build quay.io/myorg
#   ./repro.sh deploy && ./repro.sh fault
#   # let it run ~2 min, then:
#   ./collect.sh
#   ./repro.sh baseline   # re-run to compare
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NS="pctr-107793"
OC="${OC:-oc}"

cmd="${1:-}"
case "$cmd" in
  build)
    REG="${2:?usage: $0 build REGISTRY}"
    IMG="$REG/pctr107793-replicator:latest"
    echo "Building $IMG"
    podman build -t "$IMG" -f "$DIR/Dockerfile" "$DIR" 2>/dev/null \
      || docker build -t "$IMG" -f "$DIR/Dockerfile" "$DIR"
    echo "Pushing $IMG"
    podman push "$IMG" 2>/dev/null || docker push "$IMG"
    # bake the registry into the manifests
    sed -i.bak "s#REGISTRY_PLACEHOLDER#$REG#g" "$DIR"/*.yaml
    rm -f "$DIR"/*.yaml.bak
    echo "Done. Run: $0 deploy"
    ;;
  deploy)
    _check_registry
    "$OC" apply -f "$DIR/10-namespace.yaml"
    "$OC" apply -f "$DIR/20-configmap.yaml"
    "$OC" apply -f "$DIR/30-server.yaml"
    "$OC" apply -f "$DIR/40-sender.yaml"
    echo "Deployed in ns/$NS. Wait for pods, then: $0 fault  (or baseline)"
    ;;
  tracer)
    _check_registry
    "$OC" apply -f "$DIR/50-node-tracer.yaml"
    echo "Node tracer applied (data at /var/lib/pctr-107793-tracer/tracer.csv on each node)."
    ;;
  fault)
    _sed_ttl 255
    ;;
  baseline)
    _sed_ttl 64
    ;;
  clean)
    "$OC" delete namespace "$NS" --ignore-not-found
    ;;
  *)
    grep '^#   ' "$0" | sed 's/^#   //'
    exit 1
    ;;
esac

_check_registry() {
  if grep -q "REGISTRY_PLACEHOLDER" "$DIR"/*.yaml; then
    echo "ERROR: run '$0 build REGISTRY' first (REGISTRY_PLACEHOLDER still present)." >&2
    exit 1
  fi
}

_sed_ttl() {
  local ttl="$1" label
  sed -i.bak "s/^  TTL: .*/  TTL: \"$ttl\"/" "$DIR/20-configmap.yaml"
  rm -f "$DIR/20-configmap.yaml.bak"
  "$OC" apply -f "$DIR/20-configmap.yaml"
  label=$([ "$ttl" = "255" ] && echo "FAULT (TTL=255)" || echo "BASELINE (TTL=64)")
  echo "Set $label. Rolling server + senders..."
  "$OC" -n "$NS" rollout restart deploy/pctr-server deploy/pctr-sender
}
