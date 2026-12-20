#!/usr/bin/env bash
# Smoke test for the ephemeral Hold Desk dev release set on kind (Row 15 / 1.2).
# Usage: scripts/smoke-test-dev.sh --namespace <ns> [--health-path </healthz>] [--skip-helm-test]
set -euo pipefail

NS="dev-preview"
HEALTH_PATH="/healthz"
SKIP_HELM_TEST=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --namespace) NS="$2"; shift 2 ;;
    --health-path) HEALTH_PATH="$2"; shift 2 ;;
    --skip-helm-test) SKIP_HELM_TEST=1; shift ;;
    *) echo "Unknown argument: $1" >&2; exit 2 ;;
  esac
done

if [[ "$SKIP_HELM_TEST" -eq 0 ]]; then
  for rel in erp-mock hold-desk-mcp hold-desk-backend; do
    echo "Running helm test for $rel in namespace $NS..."
    helm test "$rel" -n "$NS" --timeout 120s
  done
fi

LOCAL_PORT=18080
kubectl -n "$NS" port-forward svc/hold-desk-backend "${LOCAL_PORT}:80" >/dev/null 2>&1 &
PF_PID=$!
trap 'kill "$PF_PID" >/dev/null 2>&1 || true' EXIT

for _ in $(seq 1 20); do
  if curl -fsS "http://127.0.0.1:${LOCAL_PORT}/healthz" >/dev/null 2>&1; then
    break
  fi
  sleep 1
done

echo "Checking backend health endpoint: ${HEALTH_PATH}"
curl -fsS "http://127.0.0.1:${LOCAL_PORT}${HEALTH_PATH}" >/dev/null

echo "Checking GET /api/holds..."
HOLDS_JSON="$(curl -fsS -H "x-forwarded-groups: approver" "http://127.0.0.1:${LOCAL_PORT}/api/holds")"
echo "$HOLDS_JSON" | grep -q '"id"' || { echo "FAIL: /api/holds returned no holds: $HOLDS_JSON" >&2; exit 1; }

FIRST_HOLD_ID="$(python3 -c 'import json,sys; d=json.loads(sys.argv[1]); items=d if isinstance(d,list) else (d.get("items") or d.get("holds") or []); print(items[0]["id"])' "$HOLDS_JSON")"
echo "Running POST /api/holds/${FIRST_HOLD_ID}/recommend..."
REC_JSON="$(curl -fsS -X POST \
  -H "content-type: application/json" \
  -H "x-forwarded-groups: approver" \
  -H "x-forwarded-user: preview-smoke" \
  "http://127.0.0.1:${LOCAL_PORT}/api/holds/${FIRST_HOLD_ID}/recommend")"
echo "$REC_JSON" | grep -q '"recommendation"' || { echo "FAIL: recommend returned unexpected body: $REC_JSON" >&2; exit 1; }

echo "OK: smoke test passed for namespace $NS (hold ${FIRST_HOLD_ID})"
