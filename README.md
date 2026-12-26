# release-hold-desk-deploy

Deployment model for the Hold Desk demo. One Helm chart per service (D13), plus one **release set**
that says which chart version and image digest of each service runs in each tier. Owned by
`platform-foundation`.

```
frontend -> backend -> agent -> [skill, LiteLLM, MCP] -> mock ERP
```

Services deployed here today: `erp-mock`, `hold-desk-mcp`, `hold-desk-backend` (the agent hop is a stub inside the
backend until kagent is installed; the frontend is not included yet).

| Path | Purpose |
|---|---|
| `releases/hold-desk.yaml` | The release set: services, install order, and per tier the chart version and image digest |
| `values/<tier>/<release>.yaml` | Tier differences (environment, replicas, mock-ERP admin switch) |
| `scripts/check_release_set.py` | Gate: semver versions, sha256 digests, no placeholder digest above `local`, production equals staging |
| `scripts/render-set.sh` | Renders every service for local, GKE, AKS and EKS across all tiers; kubeconform, governance policy and wiring checks |
| `scripts/install.sh` | Installs the set on a cluster in dependency order, with `helm test` after each service. Refuses EKS. `LLM=1` adds LiteLLM and llm mode |
| `charts/litellm`, `overlays/` | LiteLLM proxy chart, backend llm-mode overlay, generated skill prompts |

## One-command demo (kind)

```
scripts/demo-up-kind.sh      # builds the 4 service images locally, installs services + observability on kind
scripts/demo-down-kind.sh    # removes it
```

Needs docker, kind, kubectl, helm 4.x, git and python3, and a GHCR login: the shared `platform-service` chart is a private
package, so run `helm registry login ghcr.io` once, with a GitHub token that has `read:packages`. It prints the Hold Desk UI (http://127.0.0.1:8081) and Grafana
(http://127.0.0.1:3000, anonymous viewer, 10 dashboards) URLs. Images come from each repo's main branch into a local registry; nothing is published.
CI job `demo-kind` runs it end to end.

## Path to production

`local` (kind) -> `staging` -> `production`. Each step is a pull request that edits `releases/hold-desk.yaml`:

1. A service release publishes its chart and image, and gives a digest.
2. A PR sets the `staging` block to those versions and digests. CI refuses placeholders and unknown services.
3. After staging checks pass, a PR copies the `staging` block to `production`. CI refuses any difference,
   so production only ever runs artifacts that already ran in staging.

Staging and production are empty until the first images are published (not done yet).

## Install

```
scripts/install.sh local local        # kind cluster; needs published charts and a stamped digest
scripts/install.sh gke staging
```

The services find each other by Helm release name inside the `release-hold-desk` namespace
(`erp-mock`, `hold-desk-mcp`); `scripts/check_wiring.py` fails the render if a `*_URL` points at nothing.

## LLM mode (LiteLLM and skill prompts)

`LLM=1 scripts/install.sh <provider> <tier>` also installs `charts/litellm` (LiteLLM proxy, official non-root image pinned by
digest, amd64 and arm64) and switches the backend to `AGENT_MODE=llm` with `overlays/llm.yaml`. Model routes are defined in
the litellm chart values (`routes`); the `default` route points at Moonshot Kimi (`openai/kimi-k2.6` on `https://api.moonshot.ai/v1`) and reads the provider key from the
Secret `litellm-provider-key` (key `api-key`), which you create yourself, and the Secret `litellm-master-key` (key `master-key`, must start with `sk-`; LiteLLM v1.108 refuses to start without one, and the backend sends it as its bearer token). Nothing stores a key in git.

Skill prompts come from `release-platform-registry`. `overlays/skill-prompts.yaml` is generated:

```
python3 scripts/sync_skill_prompts.py ../release-platform-registry
```

Run it again whenever a skill prompt changes, then commit the result. LiteLLM is optional in the release set: tiers need not list it,
but if they do the digest must not be a placeholder. The LiteLLM chart has no `helm test` (the image has no shell tools to probe with).
**Verified locally:** the LiteLLM image starts with this chart's config under the chart's security settings (see the PR for the test). **Not verified:** a cluster install.

## Telemetry

The services emit traces and metrics per `docs/telemetry-contract.md` in foundation-observability. Staging and production values point
`telemetry.otlpEndpoint` at `http://otel-collector.foundation-observability:4318`. That address is an assumption from the naming grammar
(chart `otel-collector` in namespace `foundation-observability`); correct it here if the collector is installed elsewhere. Local leaves it empty.
The backend pod is annotated for Prometheus scraping; LiteLLM serves `/metrics` with the `prometheus` callback and is scraped through
`platformApps` on the Prometheus chart (LiteLLM 1.85 and later need a bearer token: set `platformApps[].bearerTokenSecret` there to the Secret `litellm-master-key`).

## kagent agent mode (`AGENT=kagent`)

`AGENT=kagent scripts/install.sh <provider> <tier>` also installs `charts/agent-bridge` and applies `overlays/kagent.yaml`, which sets the backend's `AGENT_URL` to the bridge. The backend contract does not change: it still calls `POST /v1/recommend` and a person still approves. The bridge turns that call into a kagent A2A `message/send` to the Hold Desk agent, parses the agent's JSON reply, and answers with a 502 on any failure (the backend then escalates; the bridge never invents a recommendation).

```
backend --POST /v1/recommend--> agent-bridge --A2A--> kagent agent (agents/hold-desk-agent.yaml) --> hold-desk-mcp --> mock ERP
```

- **Fallback:** the default install leaves `AGENT_URL` unset, so the rule-based stub answers. Reinstalling without `AGENT=kagent` returns to it.
- **Agent manifests:** `agents/hold-desk-agent.yaml` (ModelConfig through the LiteLLM route, RemoteMCPServer for `hold-desk-mcp`, AgentTemplate with the skill prompts, Harness, Agent). Apply them with `kubectl apply -f agents/` after kagent is installed from foundation-cluster's `releases/agent-layer`. `scripts/validate_agents.py` checks them offline against the pinned kagent CRDs.
- **Status, built, not verified:** the bridge and the contract path are unit-tested (`node --test tests/agent-bridge/bridge.test.mjs`) and were exercised end to end from the backend's `httpAgent` against a fake kagent. The agent itself has **not run**: kagent 1.0 and later run every Agent through a Harness and every Harness requires Agent Substrate (Kubernetes 1.36+, node kernel 6.7+), so it needs a Substrate-capable cluster. See foundation-cluster `spikes/d15-agent-suite/NOTES.md`.

## Network policy and data region

`charts/hold-desk-network` (installed by `scripts/install.sh` before the services) puts the namespace under default deny and lets through only the listed flows: gateway to backend, backend to ERP, MCP, LiteLLM, bridge and the audit database, MCP to ERP, Prometheus scrapes and OTLP out. No service reaches the internet unless `externalEgress.<service>.cidrs` lists a CIDR. `scripts/test-network-policy-kind.sh` proves it on kind, including the refusals.

`policy/data-region.yaml` is the data-region rule for the model provider: in staging and production a LiteLLM route must point at an endpoint approved for that tier whose verified region is in `allowedRegions` (empty by default, so nothing is allowed until a client profile fills it). `scripts/check_data_region.py` runs in CI and in `install.sh` when `LLM=1`.
