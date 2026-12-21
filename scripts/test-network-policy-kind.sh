#!/usr/bin/env bash
# Hold Desk NetworkPolicies on a live kind cluster (kindnet enforces NetworkPolicy).
# Control: before the chart everything reaches everything. After it: only the listed flows work, everything else is refused
# (including the internet), DNS still resolves, the gateway namespace reaches the backend and another namespace does not.
set -euo pipefail
cd "$(dirname "$0")/.."
NS=hdn-test; GW=tooling-agents; OTHER=hdn-intruder
IMG="docker.io/nginxinc/nginx-unprivileged:1.29-alpine@sha256:0c79d56aee561a1d81c63f00eee5fb5fe29279560cdc55e91425133104c7fbe6"
cleanup() { kubectl delete ns "$NS" "$OTHER" --ignore-not-found --wait=false >/dev/null 2>&1 || true; }
trap cleanup EXIT
pass() { echo "ok   $*"; }
die() { echo "FAIL $*"; kubectl get netpol,pods -A -o wide | head -60 || true; exit 1; }
ip() { kubectl get pod -n "$NS" "$1" -o jsonpath='{.status.podIP}'; }
reach() { local from="$1" to="$2"; kubectl exec -n "$NS" "$from" -- wget -q -T 4 -O /dev/null "http://$(ip "$to"):8080/" >/dev/null 2>&1; }
reach_from() { kubectl exec -n "$1" "$2" -- wget -q -T 4 -O /dev/null "http://$(ip "$3"):8080/" >/dev/null 2>&1; }
internet() { kubectl exec -n "$NS" "$1" -- nc -z -w 4 1.1.1.1 443 >/dev/null 2>&1; }
pod() { # ns name instance
  kubectl apply -n "$1" -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata: {name: $2, labels: {app.kubernetes.io/instance: $3}}
spec:
  containers: [{name: c, image: "$IMG", ports: [{containerPort: 8080}]}]
EOF
}
kubectl create ns "$NS"; kubectl get ns "$GW" >/dev/null 2>&1 || kubectl create ns "$GW"; kubectl create ns "$OTHER"
for s in erp-mock hold-desk-mcp hold-desk-backend litellm; do pod "$NS" "$s" "$s"; done
pod "$GW" gw-client gw-client; pod "$OTHER" intruder intruder
kubectl wait -n "$NS" --for=condition=Ready pod --all --timeout=180s
kubectl wait -n "$GW" --for=condition=Ready pod/gw-client --timeout=120s
kubectl wait -n "$OTHER" --for=condition=Ready pod/intruder --timeout=120s

reach hold-desk-mcp hold-desk-backend || die "control: mcp cannot reach backend before the policies"
reach_from "$OTHER" intruder hold-desk-backend || die "control: other namespace cannot reach backend before the policies"
pass "control: everything reaches everything with no policy"

helm install hdn charts/hold-desk-network -n "$NS" --set global.environment=local
sleep 12
reach hold-desk-backend erp-mock      || die "backend -> erp-mock must work"
reach hold-desk-backend hold-desk-mcp || die "backend -> mcp must work"
reach hold-desk-mcp erp-mock          || die "mcp -> erp-mock must work"
pass "listed flows work"
reach hold-desk-mcp hold-desk-backend && die "mcp reached backend (not a listed flow)"
reach erp-mock hold-desk-backend      && die "erp-mock reached backend"
reach erp-mock hold-desk-mcp          && die "erp-mock reached mcp"
reach litellm hold-desk-backend       && die "litellm reached backend"
pass "unlisted flows are refused"
reach_from "$GW" gw-client hold-desk-backend || die "gateway namespace must reach the backend"
reach_from "$GW" gw-client erp-mock && die "gateway namespace reached erp-mock directly"
reach_from "$OTHER" intruder hold-desk-backend && die "another namespace reached the backend"
pass "only the gateway namespace is let in, and only to the backend"
internet litellm && die "litellm reached the internet with no CIDR configured"
internet hold-desk-backend && die "backend reached the internet"
pass "no external egress by default"
kubectl exec -n "$NS" hold-desk-backend -- nslookup kubernetes.default.svc.cluster.local >/dev/null 2>&1 || die "DNS broken by the policies"
pass "DNS still resolves"
helm template hdn charts/hold-desk-network -n "$NS" --set 'externalEgress.litellm.cidrs[0]=1.1.1.0/24' | grep -q "litellm-external-egress" || die "CIDR egress policy not rendered"
helm template hdn charts/hold-desk-network -n "$NS" --set 'externalEgress.litellm.cidrs[0]=10.1.0.0/16' >/dev/null 2>&1 && die "a private CIDR was accepted for external egress"
pass "private CIDRs are refused"
helm upgrade hdn charts/hold-desk-network -n "$NS" --set 'externalEgress.litellm.cidrs[0]=1.1.1.0/24' >/dev/null
sleep 10
internet litellm || die "litellm cannot reach its listed CIDR"
internet hold-desk-backend && die "backend reached the internet when only litellm was opened"
pass "external egress is per service and per CIDR"
echo "hold-desk network policy kind test: ok"
