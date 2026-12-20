#!/usr/bin/env bash
# Deploy the Hold Desk dev release set into an ephemeral kind cluster, run the smoke test,
# and verify the negative case that a failing smoke test exits non-zero (Row 15 / 1.2).
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
CLUSTER_NAME="${CLUSTER_NAME:-dev-preview}"
PREVIEW_NS="${PREVIEW_NS:-dev-preview}"
ADAPTERS_DIR="${ADAPTERS_DIR:-$ROOT_DIR/.foundation-cluster/adapters}"
REG_NAME="kind-preview-registry"
REG_PORT="5000"
WORK_DIR="$(mktemp -d)"

cleanup() {
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

echo "=== 1. Start local OCI registry (${REG_NAME}) and attach to kind network ==="
docker rm -f "$REG_NAME" >/dev/null 2>&1 || true
docker run -d --restart=always -p "127.0.0.1:${REG_PORT}:5000" --network bridge --name "$REG_NAME" registry:2 >/dev/null
docker network connect kind "$REG_NAME" 2>/dev/null || true

for _ in $(seq 1 30); do
  if curl -fsS "http://127.0.0.1:${REG_PORT}/v2/" >/dev/null 2>&1; then
    break
  fi
  sleep 1
done

REGISTRY_DIR="/etc/containerd/certs.d/localhost:${REG_PORT}"
for node in $(kind get nodes --name "$CLUSTER_NAME"); do
  docker exec "${node}" mkdir -p "${REGISTRY_DIR}"
  printf '[host."http://%s:5000"]\n' "$REG_NAME" | docker exec -i "${node}" cp /dev/stdin "${REGISTRY_DIR}/hosts.toml"
done

echo "=== 2. Validate release set metadata ==="
python3 "$ROOT_DIR/scripts/check_release_set.py"

echo "=== 3. Build dev images from service repos and push to local registry ==="
declare -A DIGESTS
declare -A CHART_DIRS

for entry in \
  "erp-mock|erp-mock|release-erp-mock" \
  "hold-desk-mcp|hold-desk-mcp|release-hold-desk-mcp" \
  "hold-desk-backend|hold-desk-backend|release-hold-desk-backend"
do
  IFS='|' read -r release chart repo <<< "$entry"
  echo "--- Cloning and building ${repo} ---"
  git clone -q --depth 1 "https://github.com/Platform-all-the-things/${repo}" "$WORK_DIR/$repo"
  docker build -q -t "localhost:${REG_PORT}/${release}:dev" "$WORK_DIR/$repo"
  docker push -q "localhost:${REG_PORT}/${release}:dev"
  digest="$(docker inspect --format='{{index .RepoDigests 0}}' "localhost:${REG_PORT}/${release}:dev" | cut -d@ -f2)"
  if [[ -z "$digest" ]]; then
    echo "FAIL: could not resolve pushed digest for ${release}" >&2
    exit 1
  fi
  DIGESTS["$release"]="$digest"
  CHART_DIRS["$release"]="$WORK_DIR/$repo/charts/$chart"
  helm dependency build "${CHART_DIRS[$release]}" >/dev/null
  echo "Built ${release} -> localhost:${REG_PORT}/${release}:dev@${digest}"
done

echo "=== 4. Install dev release set into ephemeral namespace ${PREVIEW_NS} ==="
kubectl create namespace "$PREVIEW_NS" --dry-run=client -o yaml | kubectl apply -f -
kubectl label namespace "$PREVIEW_NS" pod-security.kubernetes.io/enforce=restricted --overwrite

for release in erp-mock hold-desk-mcp hold-desk-backend; do
  echo "--- Installing ${release} ---"
  helm upgrade --install "$release" "${CHART_DIRS[$release]}" \
    -n "$PREVIEW_NS" \
    -f "$ADAPTERS_DIR/local/values.yaml" \
    -f "$ROOT_DIR/values/local/${release}.yaml" \
    --set "image.repository=localhost:${REG_PORT}/${release}" \
    --set "image.tag=dev" \
    --set "image.digest=${DIGESTS[$release]}" \
    --wait --timeout 180s
done

echo "=== 5. Positive test: run dev preview smoke test ==="
bash "$ROOT_DIR/scripts/smoke-test-dev.sh" --namespace "$PREVIEW_NS"

echo "=== 6. Negative test: a failing smoke test must fail (exit non-zero) ==="
if bash "$ROOT_DIR/scripts/smoke-test-dev.sh" --namespace "$PREVIEW_NS" --health-path /nonexistent-smoke-check --skip-helm-test >/dev/null 2>&1; then
  echo "FAIL: smoke test unexpectedly succeeded on a nonexistent health path" >&2
  exit 1
fi
echo "OK (negative): failing smoke test returned non-zero as required"

echo "ALL DEV PREVIEW KIND CHECKS PASSED"
