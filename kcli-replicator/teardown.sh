#!/usr/bin/env bash
# PCTR-107793 — tear down the replication environment.
set -euo pipefail
kcli delete plan pctr107793 -y
kcli delete network pctr-underlay -y 2>/dev/null || true
echo "environment torn down"
