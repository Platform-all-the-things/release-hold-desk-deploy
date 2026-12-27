#!/usr/bin/env bash
# Install the Hold Desk release set on one cluster, in dependency order, from the charts in GHCR.
# Usage: [GRANTS=1] [LLM=1] [YES=1] scripts/install.sh <local|gke|aks> <local|staging|production> [adapters-dir]
# AGENT=kagent also installs the agent bridge and points the backend at it (AGENT_URL); needs kagent with the agents/ manifests applied.
# Unset AGENT (the default) keeps the rule-based stub, which is also the fallback.
# GRANTS=1 (default) applies overlays/mcp-grants.yaml to hold-desk-mcp; GRANTS=0 is allowed only in local.
# LLM=1 also installs LiteLLM and switches the backend to AGENT_MODE=llm (needs Secret litellm-provider-key).
# Refuses eks (render-and-lint only). Staging and production need a promoted, digest-pinned release set.
set -euo pipefail
cd "$(dirname "$0")/.."
provider="${1:?provider: local|gke|aks}"; env="${2:?environment: local|staging|production}"
adapters="${3:-${ADAPTERS:-../foundation-cluster/adapters}}"
GRANTS="${GRANTS:-1}"
[ "$GRANTS" = 0 ] && [ "$env" != local ] && { echo "GRANTS=0 is allowed only in local"; exit 2; }
[ "$provider" = eks ] && { echo "eks is render-and-lint only; nothing is installed there"; exit 2; }
[ -f "$adapters/$provider/values.yaml" ] || { echo "no adapter values at $adapters/$provider/values.yaml"; exit 2; }
python3 scripts/check_release_set.py
# Data-region rule: with LLM=1 outside local, the model endpoint must be approved for that tier and region (policy/data-region.yaml).
if [ "${LLM:-}" = 1 ] && [ "$env" != local ]; then python3 scripts/check_data_region.py --all || exit 1; fi
ctx="$(kubectl config current-context)"
echo "Installing tier '$env' on provider '$provider' into context '$ctx'"
[ "${YES:-}" = 1 ] || { read -r -p "Continue? [y/N] " a; [ "$a" = y ] || exit 1; }
eval "$(python3 scripts/release_set_env.py "$env")"   # sets REGISTRY, NAMESPACE, SERVICES
tmp_overlay=""
trap '[ -z "$tmp_overlay" ] || rm -f "$tmp_overlay"' EXIT
# Preflight: with GRANTS=1, refuse early if the pinned hold-desk-mcp chart does not render ConfigMap/hold-desk-mcp-grants.
if [ "$GRANTS" = 1 ]; then
  for svc in $SERVICES; do
    IFS='|' read -r release chart version digest _ _ <<<"$svc"
    [ "$release" = hold-desk-mcp ] || continue
    rendered="$(helm template "$release" "$REGISTRY/$chart" --version "$version" -n "$NAMESPACE" \
      -f "$adapters/$provider/values.yaml" -f "values/$env/$release.yaml" -f overlays/mcp-grants.yaml \
      --set "image.digest=$digest")"
    printf '%s\n' "$rendered" | python3 scripts/sync_mcp_grants.py --check-rendered - --version "$version"
  done
fi
kubectl get namespace "$NAMESPACE" >/dev/null 2>&1 || kubectl create namespace "$NAMESPACE"
helm upgrade --install hold-desk-network charts/hold-desk-network -n "$NAMESPACE" -f "$adapters/$provider/values.yaml" --wait
for svc in $SERVICES; do
  IFS='|' read -r release chart version digest optional runtest <<<"$svc"
  case "$release" in
    litellm) [ "${LLM:-}" = 1 ] || continue ;;
    agent-bridge) [ "${AGENT:-}" = kagent ] || continue ;;
    *) [ "$optional" = 1 ] && continue ;;
  esac
  extra=()
  if [ "$GRANTS" = 1 ] && [ "$release" = hold-desk-mcp ]; then extra=(-f overlays/mcp-grants.yaml); fi
  if [ "$release" = hold-desk-backend ]; then
    if [ "${LLM:-}" = 1 ] && [ "${AGENT:-}" = kagent ]; then
      # Helm replaces lists whole, so merge env keys from llm.yaml and kagent.yaml instead of letting kagent.yaml clobber llm.yaml.
      tmp_overlay="$(mktemp)"
      python3 - overlays/llm.yaml overlays/kagent.yaml "$tmp_overlay" <<'PY'
import sys, yaml
llm = yaml.safe_load(open(sys.argv[1])) or {}
kg = yaml.safe_load(open(sys.argv[2])) or {}
merged = dict(llm)
env_by_name = {}
for item in llm.get("env", []) + kg.get("env", []):
    env_by_name[item["name"]] = item
merged["env"] = list(env_by_name.values())
with open(sys.argv[3], "w", encoding="utf-8") as f:
    yaml.safe_dump(merged, f, sort_keys=False)
PY
      extra=(-f "$tmp_overlay" -f overlays/skill-prompts.yaml)
    elif [ "${LLM:-}" = 1 ]; then
      extra=(-f overlays/llm.yaml -f overlays/skill-prompts.yaml)
    elif [ "${AGENT:-}" = kagent ]; then
      extra=(-f overlays/kagent.yaml)
    fi
  fi
  helm upgrade --install "$release" "$REGISTRY/$chart" --version "$version" -n "$NAMESPACE" \
    -f "$adapters/$provider/values.yaml" -f "values/$env/$release.yaml" "${extra[@]}" \
    --set "image.digest=$digest" --wait --timeout 5m
  [ "$runtest" = 1 ] && helm test "$release" -n "$NAMESPACE" --timeout 2m
done
