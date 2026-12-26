# Runbook: what breaks, what you see, how to recover

Measured by the failure drill (`scripts/break-it/run.sh`, run nightly by `.github/workflows/break-it-kind.yml` on a kind cluster, and
`scripts/failure-drill/drill.sh` in the backend repo, run by hand against a real PostgreSQL). Numbers are from the kind run of 2026-12-24.

| Failure | What the caller sees | Recovery | Audit and ERP |
|---|---|---|---|
| PostgreSQL (audit and recommendation store) gone | Approve and recommend return **502** after about 4 s ("connection timeout"). The backend pod stays up and `/healthz` stays 200. | Bring the database back. Calls work again within about 1 s of it being ready (46 s from the kill to the first success in the drill, most of it the database restart). No backend restart needed. | No release reaches the ERP while the store is down (a release needs a durable audit record first). After recovery the chain verifies and the hold is released exactly once. |
| Model gateway (LiteLLM) gone, erroring or silent | Recommend returns **200 in under 1 s** with `escalate` and "Automatic review failed": a person reviews. A silent gateway takes the model timeout (`LLM_TIMEOUT_MS`, 90 s by default) before it degrades. | Bring the gateway back, then call recommend with `?refresh=true` to replace the stored escalation. | Nothing is released automatically. Approving an escalated hold needs a comment. |
| Backend pod killed mid-approval | The call in flight fails (connection reset). A new pod is ready in about 1 s. | Retry the approval; the pending recommendation is in the shared store, so any replica takes it. | One release, one `release_requested` and one `decided` entry; the chain verifies across both pods. |

## Where to look

- Alerts: `DeliveryExporterMissing`, `ScrapeTargetDown`, `UnapprovedHoldRelease`, `HoldDeskDatabaseDown` (see `foundation-observability` runbooks).
- Audit check: `GET /api/audit/stored` (must say `ok: true`); decision trail: `GET /api/audit?correlationId=...`.
- Backend log lines `postgres pool error (connection dropped; will reconnect on next query)` mean the pool noticed the outage and is waiting for the database.

## Known gaps found by the drill

- A database outage used to raise no alert. `HoldDeskDatabaseDown` now fires when `holddesk_database_up` is 0 for 2 minutes (backend PR 36, `foundation-observability` PR 16). Checked by unit and rule tests and the sandbox drill, not yet on a live cluster.
- A forgotten comment on an approval used to fire `UnapprovedHoldRelease` as a critical security alert. Fixed in backend PR 32.
- Before backend PR 31 the backend process exited when the database dropped. Fixed there.
- Not yet drilled: the ERP mock going away, the tool server (MCP) going away, a Kubernetes node loss, Postgres failover on a managed cloud database.
