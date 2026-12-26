#!/usr/bin/env bash
# One-command local demo: Hold Desk (frontend, backend, MCP, mock ERP) plus the observability stack
# (Prometheus, Loki, Tempo, OTel collector, Grafana) in one kind cluster. Images are built from the
# service repos' main branches into a local registry (nothing is published); charts install from their
# repo checkouts. Prints the two URLs to open. Tear down with scripts/demo-down-kind.sh.
#
# Needs: docker, kind, kubectl, helm 4.x, git, python3. Optional: DEMO_PORT_UI (default 8081), DEMO_PORT_GRAFANA (3000).
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
CLUSTER="${CLUSTER_NAME:-hold-desk-demo}"
NS_APP="release-hold-desk"
NS_OBS="foundation-observability"
REG_NAME="hold-desk-demo-registry"
REG_PORT="${DEMO_REG_PORT:-5001}"
ORG="https://github.com/Platform-all-the-things"
WORK="${DEMO_WORK_DIR:-$ROOT_DIR/.demo}"
PORT_UI="${DEMO_PORT_UI:-8081}"
PORT_GRAFANA="${DEMO_PORT_GRAFANA:-3000}"
OTLP="http://otel-collector.${NS_OBS}:4318"

say() { printf '\n=== %s ===\n' "$*"; }

for tool in docker kind kubectl helm git python3; do
  command -v "$tool" >/dev/null || { echo "missing tool: $tool" >&2; exit 1; }
done

mkdir -p "$WORK"
clone() { # repo
  if [ -d "$WORK/$1/.git" ]; then git -C "$WORK/$1" pull -q --ff-only; else git clone -q --depth 1 "$ORG/$1" "$WORK/$1"; fi
}

say "1. Cluster and local registry"
docker rm -f "$REG_NAME" >/dev/null 2>&1 || true
docker run -d --restart=always -p "127.0.0.1:${REG_PORT}:5000" --network bridge --name "$REG_NAME" registry:2 >/dev/null
kind get clusters | grep -qx "$CLUSTER" || kind create cluster --name "$CLUSTER" --config "$ROOT_DIR/scripts/kind-preview-config.yaml"
docker network connect kind "$REG_NAME" 2>/dev/null || true
for node in $(kind get nodes --name "$CLUSTER"); do
  docker exec "$node" mkdir -p "/etc/containerd/certs.d/localhost:${REG_PORT}"
  printf '[host."http://%s:5000"]\n' "$REG_NAME" | docker exec -i "$node" cp /dev/stdin "/etc/containerd/certs.d/localhost:${REG_PORT}/hosts.toml"
done
kubectl config use-context "kind-${CLUSTER}" >/dev/null

say "2. Fetch sources"
for r in release-erp-mock release-hold-desk-mcp release-hold-desk-backend release-hold-desk-frontend foundation-observability foundation-cluster; do clone "$r"; done
ADAPTER="$WORK/foundation-cluster/adapters/local/values.yaml"

say "3. Build and push images"
declare -A DIGEST
build() { # release repo
  docker build -q -t "localhost:${REG_PORT}/$1:demo" "$WORK/$2" >/dev/null
  docker push -q "localhost:${REG_PORT}/$1:demo" >/dev/null
  DIGEST[$1]="$(docker inspect --format='{{index .RepoDigests 0}}' "localhost:${REG_PORT}/$1:demo" | cut -d@ -f2)"
  echo "built $1 ${DIGEST[$1]}"
}
build erp-mock release-erp-mock
build hold-desk-mcp release-hold-desk-mcp
build hold-desk-backend release-hold-desk-backend
build hold-desk-frontend release-hold-desk-frontend

say "4. Observability stack (${NS_OBS})"
kubectl create namespace "$NS_OBS" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
for c in prometheus loki tempo otel-collector grafana; do
  helm dependency build "$WORK/foundation-observability/charts/$c" >/dev/null 2>&1 || true
  helm upgrade --install "$c" "$WORK/foundation-observability/charts/$c" -n "$NS_OBS" \
    -f "$ADAPTER" -f "$WORK/foundation-observability/charts/$c/values-local.yaml"
done

say "5. Hold Desk services (${NS_APP})"
kubectl create namespace "$NS_APP" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl label namespace "$NS_APP" pod-security.kubernetes.io/enforce=restricted --overwrite >/dev/null
install_svc() { # release chart-dir values-file
  helm dependency build "$2" >/dev/null || { echo "Could not pull platform-service from GHCR (private). See README: log in with 'helm registry login ghcr.io'." >&2; exit 1; }
  helm upgrade --install "$1" "$2" -n "$NS_APP" -f "$ADAPTER" ${3:+-f "$3"} \
    --set "image.repository=localhost:${REG_PORT}/$1" --set image.tag=demo --set "image.digest=${DIGEST[$1]}" \
    --set "telemetry.otlpEndpoint=${OTLP}" --wait --timeout 240s
}
install_svc erp-mock "$WORK/release-erp-mock/charts/erp-mock" "$ROOT_DIR/values/local/erp-mock.yaml"
install_svc hold-desk-mcp "$WORK/release-hold-desk-mcp/charts/hold-desk-mcp" "$ROOT_DIR/values/local/hold-desk-mcp.yaml"
install_svc hold-desk-backend "$WORK/release-hold-desk-backend/charts/hold-desk-backend" "$ROOT_DIR/values/local/hold-desk-backend.yaml"
install_svc hold-desk-frontend "$WORK/release-hold-desk-frontend/charts/hold-desk-frontend" "$WORK/release-hold-desk-frontend/charts/hold-desk-frontend/values-local.yaml"

say "6. Wait for everything"
kubectl -n "$NS_OBS" rollout status deploy --timeout=300s >/dev/null
kubectl -n "$NS_OBS" rollout status statefulset --timeout=300s >/dev/null 2>&1 || true
kubectl -n "$NS_APP" rollout status deploy --timeout=300s >/dev/null

say "7. Port-forwards"
pkill -f "port-forward.*${NS_APP}.*${PORT_UI}:80" 2>/dev/null || true
pkill -f "port-forward.*${NS_OBS}.*${PORT_GRAFANA}:3000" 2>/dev/null || true
kubectl -n "$NS_APP" port-forward svc/hold-desk-frontend "${PORT_UI}:80" >"$WORK/pf-ui.log" 2>&1 &
kubectl -n "$NS_OBS" port-forward svc/grafana "${PORT_GRAFANA}:3000" >"$WORK/pf-grafana.log" 2>&1 &
for _ in $(seq 1 30); do
  curl -fsS "http://127.0.0.1:${PORT_UI}/" >/dev/null 2>&1 && curl -fsS "http://127.0.0.1:${PORT_GRAFANA}/api/health" >/dev/null 2>&1 && break
  sleep 2
done
curl -fsS "http://127.0.0.1:${PORT_UI}/" >/dev/null || { echo "UI did not answer on ${PORT_UI}" >&2; exit 1; }
curl -fsS "http://127.0.0.1:${PORT_GRAFANA}/api/health" >/dev/null || { echo "Grafana did not answer on ${PORT_GRAFANA}" >&2; exit 1; }

cat <<MSG

Demo is up.
  Hold Desk UI : http://127.0.0.1:${PORT_UI}
  Grafana      : http://127.0.0.1:${PORT_GRAFANA}   (anonymous viewer; dashboards in the Engineering and Security folders)
Stop: scripts/demo-down-kind.sh
MSG
