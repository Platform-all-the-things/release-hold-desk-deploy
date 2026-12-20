#!/usr/bin/env bash
# Render every service chart of the release set for every provider and tier, using this repo's
# values/<tier>/<release>.yaml, then kubeconform and the governance policy checker.
# Usage: scripts/render-set.sh   Env: REF (default main) = ref of each service repo,
#        GOVERNANCE_DIR (default ../governance-org), ADAPTERS (default ../foundation-cluster/adapters),
#        PROVIDERS (default "local gke aks eks"), K8S_VERSION (default 1.33.0)
set -euo pipefail
cd "$(dirname "$0")/.."
REF="${REF:-main}"; GOV="${GOVERNANCE_DIR:-../governance-org}"; ADAPTERS="${ADAPTERS:-../foundation-cluster/adapters}"
PROVIDERS="${PROVIDERS:-local gke aks eks}"; K8S_VERSION="${K8S_VERSION:-1.33.0}"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT; out="dist/rendered"; mkdir -p "$out"
fail=0
python3 scripts/check_release_set.py
while IFS='|' read -r release chart repo; do
  git clone -q --depth 1 --branch "$REF" "https://github.com/Platform-all-the-things/$repo" "$work/$repo"
  helm dependency build "$work/$repo/charts/$chart" >/dev/null
  for p in $PROVIDERS; do for t in local staging production; do
    f="$out/${release}_${p}_${t}.yaml"
    if ! helm template "$release" "$work/$repo/charts/$chart" -n release-hold-desk \
        -f "$ADAPTERS/$p/values.yaml" -f "values/$t/$release.yaml" > "$f"; then echo "FAIL template $release/$p/$t"; fail=1; continue; fi
    if ! kubeconform -strict -kubernetes-version "$K8S_VERSION" "$f" >/dev/null; then kubeconform -strict -kubernetes-version "$K8S_VERSION" "$f" || true; echo "FAIL schema   $release/$p/$t"; fail=1; continue; fi
    if ! python3 "$GOV/lint/helm_policy.py" manifests "$f" >/dev/null; then python3 "$GOV/lint/helm_policy.py" manifests "$f" || true; echo "FAIL policy   $release/$p/$t"; fail=1; continue; fi
    echo "ok   render   $release/$p/$t"
  done; done
done < <(python3 -c 'import yaml;[print("|".join((s["release"],s["chart"],s["repo"]))) for s in yaml.safe_load(open("releases/hold-desk.yaml"))["services"]]')
# Cross-service wiring: every service URL env var must point at a release in this set.
python3 scripts/check_wiring.py "$out" || fail=1
echo "render-set: $([ $fail = 0 ] && echo ok || echo FAIL)"; exit $fail
