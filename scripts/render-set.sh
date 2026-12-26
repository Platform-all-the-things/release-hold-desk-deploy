#!/usr/bin/env bash
# Render every service chart of the release set for every provider and tier, using this repo's
# values/<tier>/<release>.yaml, then kubeconform and the governance policy checker.
# Usage: [GRANTS=1] scripts/render-set.sh   Env: REF (default main) = ref of each service repo, LOCAL_REPOS_DIR = use local checkouts instead,
#        GOVERNANCE_DIR (default ../governance-org), ADAPTERS (default ../foundation-cluster/adapters),
#        PROVIDERS (default "local gke aks eks"), K8S_VERSION (default 1.33.0),
#        GRANTS=1 (opt-in: also render hold-desk-mcp with overlays/mcp-grants.yaml and verify ConfigMap/hold-desk-mcp-grants)
set -euo pipefail
cd "$(dirname "$0")/.."
REF="${REF:-main}"; GOV="${GOVERNANCE_DIR:-../governance-org}"; ADAPTERS="${ADAPTERS:-../foundation-cluster/adapters}"
PROVIDERS="${PROVIDERS:-local gke aks eks}"; K8S_VERSION="${K8S_VERSION:-1.33.0}"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT; out="dist/rendered"; mkdir -p "$out"
fail=0
python3 scripts/check_release_set.py
render_one() {  # name chart-dir release provider tier [extra -f args...]
  local name="$1" dir="$2" release="$3" p="$4" t="$5"; shift 5
  local f="$out/${name}_${p}_${t}.yaml"
  if ! helm template "$release" "$dir" -n release-hold-desk -f "$ADAPTERS/$p/values.yaml" -f "values/$t/$release.yaml" "$@" > "$f"; then echo "FAIL template $name/$p/$t"; fail=1; return; fi
  if ! kubeconform -strict -kubernetes-version "$K8S_VERSION" "$f" >/dev/null; then kubeconform -strict -kubernetes-version "$K8S_VERSION" "$f" || true; echo "FAIL schema   $name/$p/$t"; fail=1; return; fi
  if ! python3 "$GOV/lint/helm_policy.py" manifests "$f" >/dev/null; then python3 "$GOV/lint/helm_policy.py" manifests "$f" || true; echo "FAIL policy   $name/$p/$t"; fail=1; return; fi
  echo "ok   render   $name/$p/$t"
}
while IFS='|' read -r release chart repo local; do
  if [ "$local" = 1 ]; then dir="charts/$chart"
  elif [ -n "${LOCAL_REPOS_DIR:-}" ]; then dir="$LOCAL_REPOS_DIR/$repo/charts/$chart"   # dev: use local checkouts
  else
    git clone -q --depth 1 --branch "$REF" "https://github.com/Platform-all-the-things/$repo" "$work/$repo"
    dir="$work/$repo/charts/$chart"
  fi
  helm dependency build "$dir" >/dev/null
  for p in $PROVIDERS; do for t in local staging production; do
    render_one "$release" "$dir" "$release" "$p" "$t"
    # The MCP server again with the fail-closed tool grant kill switch (opt-in GRANTS=1).
    if [ "${GRANTS:-}" = 1 ] && [ "$release" = hold-desk-mcp ]; then
      render_one "${release}-grants" "$dir" "$release" "$p" "$t" -f overlays/mcp-grants.yaml
      if ! python3 scripts/sync_mcp_grants.py --check-rendered "$out/${release}-grants_${p}_${t}.yaml" >/dev/null; then
        python3 scripts/sync_mcp_grants.py --check-rendered "$out/${release}-grants_${p}_${t}.yaml" || true
        echo "FAIL grants   ${release}-grants/$p/$t"; fail=1
      fi
    fi
    # The backend again in AGENT_MODE=llm (LiteLLM route plus mounted skill prompts).
    if [ "$release" = hold-desk-backend ]; then render_one "${release}-llm" "$dir" "$release" "$p" "$t" -f overlays/llm.yaml -f overlays/skill-prompts.yaml; fi
    # The backend again with AGENT_URL pointing at the agent bridge (AGENT=kagent).
    if [ "$release" = hold-desk-backend ]; then render_one "${release}-kagent" "$dir" "$release" "$p" "$t" -f overlays/kagent.yaml; fi
  done; done
done < <(python3 -c 'import yaml;[print("|".join((s["release"],s["chart"],s["repo"],"1" if s.get("local") else "0"))) for s in yaml.safe_load(open("releases/hold-desk.yaml"))["services"]]')
# The namespace NetworkPolicies (default deny plus the listed flows).
for p in $PROVIDERS; do for t in local staging production; do render_one hold-desk-network charts/hold-desk-network hold-desk-network "$p" "$t"; done; done
# Cross-service wiring: every service URL env var must point at a release in this set.
python3 scripts/check_wiring.py "$out" || fail=1
echo "render-set: $([ $fail = 0 ] && echo ok || echo FAIL)"; exit $fail
