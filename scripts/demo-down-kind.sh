#!/usr/bin/env bash
# Removes the demo cluster, its local registry and the port-forwards started by demo-up-kind.sh.
set -uo pipefail
CLUSTER="${CLUSTER_NAME:-hold-desk-demo}"
pkill -f "port-forward.*release-hold-desk" 2>/dev/null || true
pkill -f "port-forward.*foundation-observability" 2>/dev/null || true
kind delete cluster --name "$CLUSTER" || true
docker rm -f hold-desk-demo-registry >/dev/null 2>&1 || true
echo "demo removed"
