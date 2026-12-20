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
| `scripts/install.sh` | Installs the set on a cluster in dependency order, with `helm test` after each service. Refuses EKS |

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
