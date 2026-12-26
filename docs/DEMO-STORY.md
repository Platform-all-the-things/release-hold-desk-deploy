# Hold Desk demo: one hold, from blocked to approved to audited (10 minutes)

Audience: someone who runs order-to-cash or a finance operations team. They have never seen the platform.
Setup: `helm registry login ghcr.io` once (token with `read:packages`), then `scripts/demo-up-kind.sh` (kind cluster; UI on http://127.0.0.1:8081, Grafana on http://127.0.0.1:3000). Open the UI, Grafana
("Security / Approvals and policy violations" and "Hold Desk / Value") and keep a terminal ready for the audit check.

## The story

| Min | Say | Show |
|---|---|---|
| 0-1 | "An order is stuck because the customer is over their credit limit. Today someone opens three screens, reads the history and decides." | The hold list in the UI. Pick a credit hold on a customer over their limit. |
| 1-3 | "The agent reads the same facts and recommends. It never releases anything." | Open the hold. Read the recommendation, the rationale, and the evidence (which tools it called, what each returned). |
| 3-5 | "You decide. If you go against the agent you must say why." | Approve against a `keep_hold` recommendation: it asks for a comment. Add one and confirm. The hold is released in the ERP. |
| 5-6 | "Nothing the agent did can release a hold without a named person." | Try the same approval as a user who is not an approver: refused. In Grafana, "Releases without approval" stays at 0. |
| 6-8 | "Everything is on the record." | `curl /api/audit/stored` shows `ok: true`; the hold's decision trail shows recommendation, release requested, decided, by whom. |
| 8-9 | "And when things break, it fails safe." | Stop the database: approvals are refused, nothing is released, the service stays up. Start it: the approval works. (Numbers in `docs/RUNBOOK-break-it.md`.) |
| 9-10 | "This is how we know it is worth running." | The value dashboard: time to clear, agreement with the agent, model cost per recommendation. |

## Say this if asked

- *Can the agent release a hold by itself?* No. The ERP release call exists only behind an approval by a named approver.
- *What if the model is wrong or down?* A down model gives "escalate to a person". A "release" the stage rules say to keep is downgraded to escalate.
- *Where does the data go?* The model sees redacted facts only; the data-region rule and network policies are in `policy/`.

## First real user: test script (30 minutes, you watch, they drive)

Do not explain the screen. Say: "Here are three blocked orders. Decide what to do with each, and talk out loud."

1. Hold within limit (agent says release). Task: clear it.
2. Hold over limit with overdue invoices (agent says keep_hold). Task: decide.
3. Hold where you disagree with the agent. Task: clear it anyway.

Record, per hold: seconds from opening to decision, whether they agreed with the agent, where they paused or misread, and the first thing they asked.
After the third hold ask: "What would you need to see to trust this on a Monday morning with 200 holds?" and "What did the agent say that you did not believe?"

Before the session: re-run `scripts/demo-up-kind.sh` to reset the mock ERP holds, give them an approver account for the OIDC sign-in,
and agree they can stop at any time. The three numbers on the value dashboard are the result sheet.

## Not covered yet

Real ERP data, a hosted instance a user can reach without you, and more than the credit stage (pricing is wired but not in this story).
