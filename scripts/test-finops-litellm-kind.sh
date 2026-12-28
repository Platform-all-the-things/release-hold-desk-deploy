#!/usr/bin/env bash
# End-to-end verification of Row 18 (FinOps spend caps and Prometheus callbacks via LiteLLM) on kind.
# Deploys pinned Postgres 18 + fake OpenAI-compatible provider + charts/litellm with budgets.enabled=true
# in a PodSecurity-restricted namespace, creates a virtual key with max_budget=0.15, verifies:
#   - 1st call succeeds (cost 0.20 USD against fake provider),
#   - Prometheus /metrics callback emits litellm_* series,
#   - Negative: 2nd call after budget exhaustion is refused (HTTP 429 or budget error),
#   - Negative: invalid key is refused (HTTP 401).
set -euo pipefail
cd "$(dirname "$0")/.."

NS="finops-litellm-ci"
PG_IMAGE="docker.io/library/postgres:18@sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529efb48637fae579"
NODE_IMAGE="node:22-alpine@sha256:83d923b3c7447fd998cbada9d918d67f64efc7375a104f4ce681f0e8cd496400"
MASTER_KEY="sk-finops-$(openssl rand -hex 24)"
PG_PASS="$(openssl rand -hex 16)"
PF_PID=""
WORK_DIR="$(mktemp -d)"

cleanup() {
  if [ -n "$PF_PID" ]; then kill "$PF_PID" >/dev/null 2>&1 || true; fi
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

echo "==> Step 0: Run FinOps verifier unit tests"
python3 -m unittest tests/test_finops_litellm.py -v

echo "==> Step 1: Create PodSecurity-restricted namespace ${NS}"
kubectl get ns "$NS" >/dev/null 2>&1 || kubectl create ns "$NS"
kubectl label ns "$NS" pod-security.kubernetes.io/enforce=restricted --overwrite >/dev/null

kubectl -n "$NS" delete secret litellm-master-key litellm-provider-key litellm-pg-auth --ignore-not-found >/dev/null
kubectl -n "$NS" create secret generic litellm-master-key --from-literal=master-key="$MASTER_KEY" >/dev/null
kubectl -n "$NS" create secret generic litellm-provider-key --from-literal=api-key="fake-local-only" >/dev/null
kubectl -n "$NS" create secret generic litellm-pg-auth \
  --from-literal=password="$PG_PASS" \
  --from-literal=database-url="postgresql://postgres:${PG_PASS}@litellm-pg:5432/litellm" >/dev/null

echo "==> Step 2: Deploy pinned Postgres 18 for LiteLLM virtual-key budget storage"
kubectl -n "$NS" apply -f - <<EOF
apiVersion: v1
kind: Service
metadata:
  name: litellm-pg
spec:
  selector:
    app: litellm-pg
  ports:
    - port: 5432
      targetPort: 5432
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: litellm-pg
spec:
  replicas: 1
  selector:
    matchLabels:
      app: litellm-pg
  template:
    metadata:
      labels:
        app: litellm-pg
    spec:
      securityContext:
        runAsNonRoot: true
        runAsUser: 999
        runAsGroup: 999
        fsGroup: 999
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: postgres
          image: ${PG_IMAGE}
          ports:
            - containerPort: 5432
          env:
            - name: POSTGRES_USER
              value: postgres
            - name: POSTGRES_DB
              value: litellm
            - name: POSTGRES_PASSWORD
              valueFrom:
                secretKeyRef:
                  name: litellm-pg-auth
                  key: password
            - name: PGDATA
              value: /var/lib/postgresql/pgdata
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          readinessProbe:
            exec:
              command: ["pg_isready", "-U", "postgres", "-d", "litellm", "-h", "127.0.0.1"]
            periodSeconds: 3
          volumeMounts:
            - name: data
              mountPath: /var/lib/postgresql
            - name: run
              mountPath: /var/run/postgresql
            - name: tmp
              mountPath: /tmp
      volumes:
        - name: data
          emptyDir: {}
        - name: run
          emptyDir: {}
        - name: tmp
          emptyDir: {}
EOF

echo "==> Step 3: Deploy fake OpenAI-compatible provider (deterministic token usage)"
kubectl -n "$NS" apply -f - <<EOF
apiVersion: v1
kind: ConfigMap
metadata:
  name: fake-provider-script
data:
  server.mjs: |
    import http from "node:http";
    const srv = http.createServer((req, res) => {
      if (req.url === "/healthz") {
        res.writeHead(200, { "content-type": "text/plain" });
        res.end("ok");
        return;
      }
      let raw = "";
      req.on("data", (c) => { raw += c; });
      req.on("end", () => {
        res.writeHead(200, { "content-type": "application/json" });
        res.end(JSON.stringify({
          id: "chatcmpl-fake-finops",
          object: "chat.completion",
          created: Math.floor(Date.now() / 1000),
          model: "fake-finops-model",
          choices: [{
            index: 0,
            message: { role: "assistant", content: JSON.stringify({ recommendation: "escalate", rationale: "fake provider", evidence: [] }) },
            finish_reason: "stop"
          }],
          usage: { prompt_tokens: 100, completion_tokens: 100, total_tokens: 200 }
        }));
      });
    });
    srv.listen(8080, "0.0.0.0");
---
apiVersion: v1
kind: Service
metadata:
  name: fake-provider
spec:
  selector:
    app: fake-provider
  ports:
    - port: 8080
      targetPort: 8080
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: fake-provider
spec:
  replicas: 1
  selector:
    matchLabels:
      app: fake-provider
  template:
    metadata:
      labels:
        app: fake-provider
    spec:
      securityContext:
        runAsNonRoot: true
        runAsUser: 1000
        runAsGroup: 1000
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: fake-provider
          image: ${NODE_IMAGE}
          args: ["node", "/app/server.mjs"]
          ports:
            - containerPort: 8080
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          readinessProbe:
            httpGet:
              path: /healthz
              port: 8080
            periodSeconds: 3
          volumeMounts:
            - name: script
              mountPath: /app
              readOnly: true
      volumes:
        - name: script
          configMap:
            name: fake-provider-script
EOF

kubectl -n "$NS" rollout status deploy/litellm-pg --timeout=180s
kubectl -n "$NS" rollout status deploy/fake-provider --timeout=120s

echo "==> Step 4: Install charts/litellm with FinOps budgets enabled and fake provider route"
cat > "$WORK_DIR/finops-values.yaml" <<'YAML'
global:
  cloud:
    provider: local
  environment: local
routes:
  - name: default
    model: openai/fake-finops-model
    apiBase: http://fake-provider:8080/v1
    inputCostPerToken: 0.001
    outputCostPerToken: 0.001
budgets:
  enabled: true
  defaultMaxBudget: 5.0
  budgetDuration: "1d"
env:
  - name: HOME
    value: /tmp
  - name: LLM_API_KEY
    valueFrom:
      secretKeyRef:
        name: litellm-provider-key
        key: api-key
        optional: true
  - name: LITELLM_TELEMETRY
    value: "False"
  - name: LITELLM_LOCAL_MODEL_COST_MAP
    value: "True"
  - name: LITELLM_MASTER_KEY
    valueFrom:
      secretKeyRef:
        name: litellm-master-key
        key: master-key
  - name: DATABASE_URL
    valueFrom:
      secretKeyRef:
        name: litellm-pg-auth
        key: database-url
  - name: STORE_MODEL_IN_DB
    value: "False"
probes:
  readiness:
    httpGet:
      path: /health/readiness
      port: http
    initialDelaySeconds: 15
    periodSeconds: 5
    failureThreshold: 30
  liveness:
    httpGet:
      path: /health/liveliness
      port: http
    initialDelaySeconds: 45
    periodSeconds: 20
YAML

helm dependency build charts/litellm >/dev/null
helm upgrade --install litellm charts/litellm -n "$NS" \
  -f charts/litellm/values-local.yaml \
  -f "$WORK_DIR/finops-values.yaml" \
  --wait --timeout 5m

echo "==> Step 5: Port-forward LiteLLM and verify virtual-key max_budget, Prometheus callback, and refusals"
kubectl -n "$NS" port-forward svc/litellm 14000:80 >/dev/null 2>&1 &
PF_PID=$!
for _ in $(seq 1 20); do
  if curl -fsS http://127.0.0.1:14000/health/liveliness >/dev/null 2>&1; then break; fi
  sleep 1
done

LITELLM_MASTER_KEY="$MASTER_KEY" python3 scripts/verify_finops_litellm.py \
  --base-url http://127.0.0.1:14000 \
  --model default \
  --max-budget 0.15 \
  --poll-seconds 45

echo "finops-litellm-kind: ok"
