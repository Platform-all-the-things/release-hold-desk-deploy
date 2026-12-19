#!/usr/bin/env bash
# Install the Hold Desk release set on one cluster, in dependency order, from the charts in GHCR.
# Usage: [LLM=1] [YES=1] scripts/install.sh <local|gke|aks> <local|staging|production> [adapters-dir]
# LLM=1 also installs LiteLLM and switches the backend to AGENT_MODE=llm (needs Secret litellm-provider-key).
# Refuses eks (render-and-lint only). Staging and production need a promoted, digest-pinned release set.
set -euo pipefail
cd "$(dirname "$0")/.."
provider="${1:?provider: local|gke|aks}"; env="${2:?environment: local|staging|production}"
adapters="${3:-${ADAPTERS:-../foundation-cluster/adapters}}"
[ "$provider" = eks ] && { echo "eks is render-and-lint only; nothing is installed there"; exit 2; }
[ -f "$adapters/$provider/values.yaml" ] || { echo "no adapter values at $adapters/$provider/values.yaml"; exit 2; }
python3 scripts/check_release_set.py
ctx="$(kubectl config current-context)"
echo "Installing tier '$env' on provider '$provider' into context '$ctx'"
[ "${YES:-}" = 1 ] || { read -r -p "Continue? [y/N] " a; [ "$a" = y ] || exit 1; }
eval "$(python3 scripts/release_set_env.py "$env")"   # sets REGISTRY, NAMESPACE, SERVICES
kubectl get namespace "$NAMESPACE" >/dev/null 2>&1 || kubectl create namespace "$NAMESPACE"
for svc in $SERVICES; do
  IFS='|' read -r release chart version digest optional runtest <<<"$svc"
  [ "$optional" = 1 ] && [ "${LLM:-}" != 1 ] && continue
  extra=()
  if [ "${LLM:-}" = 1 ] && [ "$release" = hold-desk-backend ]; then extra=(-f overlays/llm.yaml -f overlays/skill-prompts.yaml); fi
  helm upgrade --install "$release" "$REGISTRY/$chart" --version "$version" -n "$NAMESPACE" \
    -f "$adapters/$provider/values.yaml" -f "values/$env/$release.yaml" "${extra[@]}" \
    --set "image.digest=$digest" --wait --timeout 5m
  [ "$runtest" = 1 ] && helm test "$release" -n "$NAMESPACE" --timeout 2m
done
