#!/usr/bin/env bash
# Prepares the break-it test on the kind demo: adds PostgreSQL (audit store) and a mock model gateway, then reinstalls the backend
# with the shared audit store and llm mode. Run after scripts/demo-up-kind.sh. Optional BACKEND_SRC=<path to a backend checkout>
# builds that tree into the demo registry first (to test a fix before it is merged).
set -euo pipefail
cd "$(dirname "$0")/../.."
NS=release-hold-desk; REG_PORT="${DEMO_REG_PORT:-5001}"; WORK="${DEMO_WORK_DIR:-$PWD/.demo}"
if [ -n "${BACKEND_SRC:-}" ]; then
  docker build -q -t "localhost:${REG_PORT}/hold-desk-backend:demo" "$BACKEND_SRC" >/dev/null
  docker push -q "localhost:${REG_PORT}/hold-desk-backend:demo" >/dev/null
fi
DIGEST="$(docker inspect --format='{{index .RepoDigests 0}}' "localhost:${REG_PORT}/hold-desk-backend:demo" | cut -d@ -f2)"
kubectl -n $NS apply -f scripts/break-it/fixtures.yaml
kubectl -n $NS rollout status deploy/audit-db deploy/litellm --timeout=180s
helm upgrade --install hold-desk-backend "$WORK/release-hold-desk-backend/charts/hold-desk-backend" -n $NS \
  -f "$WORK/foundation-cluster/adapters/local/values.yaml" -f values/local/hold-desk-backend.yaml \
  -f overlays/llm.yaml -f overlays/skill-prompts.yaml -f scripts/break-it/backend-values.yaml \
  --set image.repository="localhost:${REG_PORT}/hold-desk-backend" --set image.tag=demo --set "image.digest=${DIGEST}" \
  --set telemetry.otlpEndpoint=http://otel-collector.foundation-observability:4318 --wait --timeout 240s
# Prometheus only learns alert state it can evaluate: show it the backend is being scraped.
echo "backend digest: ${DIGEST}"
