#!/usr/bin/env bash
# Hold Desk sign-in on a live cluster: Keycloak (local provider) + the hold-desk-auth chart in front of a header-echo upstream.
# Proves: no credentials means redirected to the provider; forged identity headers are refused; a valid token or a browser login
# reaches the upstream with the verified user and groups only; a client-supplied groups header cannot widen them; a tampered or
# foreign token is refused.
set -euo pipefail
cd "$(dirname "$0")/.."
NS=oidc-test
CURL="docker.io/curlimages/curl@sha256:7e4453d5b75226300a567e6b7b865d8c0da503d1550bbf5cd57849d69c8d9d4c"
NODE="docker.io/library/node:22-alpine@sha256:83d923b3c7447fd998cbada9d918d67f64efc7375a104f4ce681f0e8cd496400"
cleanup() { kubectl delete ns "$NS" --ignore-not-found --wait=false >/dev/null 2>&1 || true; }
trap cleanup EXIT
pass() { echo "ok   $*"; }
die() { echo "FAIL $*"; kubectl get pods -n "$NS" -o wide || true; kubectl logs -n "$NS" deploy/hold-desk-auth --tail=40 || true; exit 1; }

kubectl create ns "$NS"
kubectl -n "$NS" create configmap keycloak-realm --from-file=realm.json=tests/oidc/realm.json
kubectl -n "$NS" apply -f tests/oidc/keycloak.yaml
kubectl -n "$NS" apply -f - <<EOF
apiVersion: v1
kind: Pod
metadata: {name: hold-desk-backend, labels: {app: echo}}
spec:
  containers:
    - name: echo
      image: $NODE
      command: ["node", "-e", "require('http').createServer((q,s)=>{s.setHeader('content-type','application/json');s.end(JSON.stringify(q.headers))}).listen(8080)"]
      ports: [{containerPort: 8080}]
---
apiVersion: v1
kind: Service
metadata: {name: hold-desk-backend}
spec: {selector: {app: echo}, ports: [{port: 80, targetPort: 8080}]}
---
apiVersion: v1
kind: Pod
metadata: {name: client}
spec:
  containers: [{name: c, image: $CURL, command: ["sleep", "3600"]}]
EOF
kubectl -n "$NS" create secret generic hold-desk-oidc --from-literal=client-secret=local-demo-client-secret --from-literal=cookie-secret="$(head -c 24 /dev/urandom | base64 | tr '+/' '-_' | head -c 32)"
kubectl -n "$NS" rollout status deploy/keycloak --timeout=420s
kubectl -n "$NS" wait --for=condition=Ready pod/hold-desk-backend pod/client --timeout=180s

(cd charts/hold-desk-auth && helm dependency build >/dev/null)
helm install auth charts/hold-desk-auth -n "$NS" -f charts/hold-desk-auth/values-local.yaml --set fullnameOverride=hold-desk-auth --set global.cloud.provider=local --set global.cloud.region=local --wait --timeout 240s
kubectl -n "$NS" exec -i client -- sh -c 'cat > /tmp/login-flow.sh' < tests/oidc/login-flow.sh
P=http://hold-desk-auth
x() { kubectl exec -n "$NS" client -- "$@"; }
token() { x sh -c "curl -s -d grant_type=password -d client_id=hold-desk -d client_secret=local-demo-client-secret -d username=$1 -d password=demo http://keycloak:8080/realms/holddesk/protocol/openid-connect/token" | python3 -c 'import json,sys;print(json.load(sys.stdin)["access_token"])'; }
code() { x curl -s -o /dev/null -w '%{http_code}' "$@"; }

[ "$(code "$P/x")" = 302 ] || die "no credentials must redirect to the provider"
[ "$(x curl -s -o /dev/null -w '%{redirect_url}' "$P/x" | grep -c 'keycloak:8080/realms/holddesk')" = 1 ] || die "redirect does not go to the provider"
pass "no credentials: redirected to the provider"
[ "$(code -H 'x-forwarded-user: root' -H 'x-forwarded-groups: approver' "$P/x")" = 302 ] || die "forged identity headers were accepted"
pass "forged identity headers without a token are refused"

A=$(token approver1); C=$(token clerk1)
out=$(x curl -s -H "Authorization: Bearer $A" "$P/x") || die "approver token"
echo "$out" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["x-forwarded-groups"]=="approver", d; assert d["x-forwarded-user"]=="approver1@example.invalid", d' || die "approver headers wrong: $out"
pass "approver token: upstream sees user approver1@example.invalid and groups approver"
out=$(x curl -s -H "Authorization: Bearer $C" -H 'x-forwarded-groups: approver' -H 'x-forwarded-user: boss@example.invalid' "$P/x")
echo "$out" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["x-forwarded-groups"]=="clerk", d; assert d["x-forwarded-user"]=="clerk1@example.invalid", d' || die "client headers widened the identity: $out"
pass "clerk token with forged approver headers: upstream still sees clerk"
# Change the FIRST character of the signature. The last character of a base64url RS256 signature carries four padding bits, so
# replacing it can leave the decoded signature unchanged and the token valid (about 1 run in 16 failed on that).
sig="${A##*.}"; first="${sig:0:1}"; swap=A; [ "$first" = A ] && swap=B
bad="${A%.*}.${swap}${sig:1}"
[ "$(code -H "Authorization: Bearer $bad" "$P/x")" != 200 ] || die "tampered token accepted"
[ "$(code -H "Authorization: Bearer not-a-token" "$P/x")" != 200 ] || die "garbage token accepted"
pass "tampered and garbage tokens are refused"
out=$(x sh /tmp/login-flow.sh auditor1 "$P" demo) || die "browser login flow"
echo "$out" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["x-forwarded-groups"]=="auditor", d; assert d["x-forwarded-user"]=="auditor1@example.invalid", d' || die "login flow headers wrong: $out"
pass "browser login (authorization code, PKCE) as auditor1: upstream sees auditor"
[ "$(x curl -s -o /dev/null -w '%{http_code}' -d username=approver1 -d password=wrong -d grant_type=password -d client_id=hold-desk -d client_secret=local-demo-client-secret http://keycloak:8080/realms/holddesk/protocol/openid-connect/token)" != 200 ] || die "wrong password accepted"
pass "wrong password is refused by the provider"
echo "hold desk oidc kind test: ok"
