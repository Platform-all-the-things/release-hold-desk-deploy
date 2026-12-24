#!/usr/bin/env bash
# Break-it scenarios against the local kind demo (after scripts/demo-up-kind.sh and scripts/break-it/setup.sh).
# Usage: scripts/break-it/run.sh <db|llm|pod|all>   Needs bash 4+ (brew install bash), kubectl, curl, python3.
# Each scenario takes a fresh open hold, kills one dependency mid-approval, and prints what the caller saw, how long recovery
# took, what Prometheus alerted, and whether the audit chain still verifies with an entry for every decision.
set -uo pipefail
NS=release-hold-desk; OBS=foundation-observability
API=http://127.0.0.1:18080; PROM=http://127.0.0.1:19090; ERP=http://127.0.0.1:18081
now() { python3 -c 'import time;print(int(time.time()*1000))'; }
log() { printf '%s  %s\n' "$(date +%H:%M:%S)" "$*"; }

forward() { # name ns svc local remote : restarts the tunnel whenever the pod behind it is replaced
  ( while true; do kubectl -n "$2" port-forward "svc/$3" "$4:$5" >/dev/null 2>&1; sleep 0.5; done ) &
  PIDS+=($!)
}
PIDS=(); trap 'kill "${PIDS[@]}" 2>/dev/null; pkill -f "port-forward svc/" 2>/dev/null' EXIT
pkill -f "port-forward svc/" 2>/dev/null; sleep 1
forward be $NS hold-desk-backend 18080 80
forward pr $OBS prometheus 19090 9090
forward erp $NS erp-mock 18081 80
sleep 3

code() { curl -s -o /tmp/break-it.body -w '%{http_code}' --max-time "${T:-20}" "$@"; }
recommend() { T=40 code -XPOST "$API/api/holds/$1/recommend"; }
approve() { T=30 code -XPOST -H 'x-forwarded-user: kb' -H 'content-type: application/json' -d '{"decision":"approve","comment":"break-it"}' "$API/api/holds/$1/decision"; }
erp_status() { curl -s --max-time 5 "$ERP/v1/holds/$1" | python3 -c 'import sys,json;print(json.load(sys.stdin)["status"])' 2>/dev/null || echo "?"; }
open_hold() { curl -s "$ERP/v1/holds" | python3 -c 'import sys,json;d=[h for h in json.load(sys.stdin)["items"] if h["status"]=="open"];print(d[0]["id"] if d else "")' 2>/dev/null; }
alerts() { curl -s --max-time 5 "$PROM/api/v1/alerts" | python3 -c 'import sys,json;a=json.load(sys.stdin)["data"]["alerts"];print(", ".join(sorted({x["labels"]["alertname"]+"("+x["state"]+")" for x in a})) or "none")' 2>/dev/null || echo "?"; }
audit() { curl -s --max-time 10 "$API/api/audit/stored" | python3 -c 'import sys,json;d=json.load(sys.stdin);print("ok=%s writers=%d entries=%d"%(d.get("ok"),len(d.get("writers",[])),sum(w.get("length",0) for w in d.get("writers",[]))))' 2>/dev/null || echo "audit endpoint unavailable"; }
wait_ready() { local t0; t0=$(now); until [ "$(T=3 code "$API/healthz")" = 200 ]; do sleep 0.5; [ $(( $(now) - t0 )) -gt 120000 ] && { echo timeout; return; }; done; echo "$(( $(now) - t0 )) ms"; }

scenario_db() {
  local h; h=$(open_hold); log "DB: hold $h"; log "recommend -> $(recommend "$h")"
  kubectl -n $NS scale deploy/audit-db --replicas=0 >/dev/null; kubectl -n $NS wait --for=delete pod -l app=audit-db --timeout=60s >/dev/null 2>&1
  log "database killed. approve while down -> HTTP $(approve "$h") $(head -c 160 /tmp/break-it.body)"
  log "ERP status of $h while down: $(erp_status "$h") (must still be open)"
  log "recommend while down -> HTTP $(recommend "$h")"
  local t0; t0=$(now); sleep 45; log "alerts after 45s down: $(alerts)"
  kubectl -n $NS scale deploy/audit-db --replicas=1 >/dev/null; kubectl -n $NS rollout status deploy/audit-db --timeout=120s >/dev/null
  local r=0; until [ "$(approve "$h")" = 200 ]; do sleep 1; r=$((r+1)); [ $r -gt 60 ] && break; done
  log "approve retry succeeded after DB back; took ${r}s of retries; recovery since kill $(( ($(now) - t0) / 1000 ))s; ERP status: $(erp_status "$h")"
  log "audit: $(audit)"; log "alerts: $(alerts)"
}
scenario_llm() {
  local h; h=$(open_hold); log "LLM: hold $h"
  kubectl -n $NS scale deploy/litellm --replicas=0 >/dev/null; kubectl -n $NS wait --for=delete pod -l app=litellm --timeout=60s >/dev/null 2>&1
  local t0; t0=$(now); log "recommend with gateway down -> HTTP $(recommend "$h") in $(( $(now) - t0 )) ms: $(head -c 220 /tmp/break-it.body)"
  log "approve against escalation without comment -> HTTP $(T=30 code -XPOST -H 'x-forwarded-user: kb' -H 'content-type: application/json' -d '{"decision":"approve"}' "$API/api/holds/$h/decision")"
  sleep 30; log "alerts after gateway down: $(alerts)"
  kubectl -n $NS scale deploy/litellm --replicas=1 >/dev/null; kubectl -n $NS rollout status deploy/litellm --timeout=120s >/dev/null
  log "recommend refresh after recovery -> HTTP $(T=40 code -XPOST "$API/api/holds/$h/recommend?refresh=true") $(python3 -c 'import json;d=json.load(open("/tmp/break-it.body"));print(d.get("recommendation"),d.get("degraded",""))' 2>/dev/null)"
  log "approve -> HTTP $(approve "$h"); ERP status $(erp_status "$h")"; log "audit: $(audit)"
}
scenario_pod() {
  local h; h=$(open_hold); log "POD: hold $h"; log "recommend -> $(recommend "$h")"
  local pod; pod=$(kubectl -n $NS get pod -l app.kubernetes.io/name=hold-desk-backend -o name | head -1)
  kubectl -n $NS delete "$pod" --grace-period=0 --force --wait=false >/dev/null 2>&1   # killed first, so the approval below really meets a dead or restarting pod
  local t0; t0=$(now); log "approve while the pod is gone -> HTTP $(approve "$h") $(head -c 160 /tmp/break-it.body)"
  log "backend ready again after $(wait_ready) (from kill)"; sleep 5
  local r=0 c; until c=$(approve "$h"); [ "$c" = 200 ] || [ "$c" = 409 ]; do sleep 1; r=$((r+1)); [ $r -gt 60 ] && break; done
  log "approve retry on the new pod -> HTTP $c after ${r}s of retries; ERP status $(erp_status "$h") (released once)"
  log "alerts: $(alerts)"
  sleep 3; log "audit: $(audit)"
  log "decision trail for $h: $(curl -s "$API/api/audit" | python3 -c 'import sys,json;print([e["event"] for e in json.load(sys.stdin)["items"] if e.get("holdId")=="'"$h"'"])')"
}
case "${1:-all}" in db) scenario_db;; llm) scenario_llm;; pod) scenario_pod;; all) scenario_db; scenario_llm; scenario_pod;; *) echo "usage: $0 db|llm|pod|all"; exit 2;; esac
