// Contract bridge: Hold Desk agent contract v1 in, kagent A2A out. Zero dependencies.
//   POST /v1/recommend  { "holdId": "H-2001", "stage": "credit" }
//   -> kagent A2A message/send (JSON-RPC 2.0) to KAGENT_A2A_ENDPOINT
//   <- { "recommendation", "rationale", "evidence" } or 502 { "error" }. It never invents a recommendation:
//   any agent, transport or parse failure is a 502, and the backend turns that into an escalate.
import http from "node:http";
import { randomUUID, timingSafeEqual } from "node:crypto";
import { realpathSync } from "node:fs";
import { fileURLToPath } from "node:url";

export const RECOMMENDATIONS = ["release", "keep_hold", "escalate"];
const HOLD_ID = /^[A-Za-z0-9_-]{1,64}$/;
const CORR_ID = /^[A-Za-z0-9_.-]{1,128}$/;

function isPlainObject(v) {
  return Boolean(v) && typeof v === "object" && !Array.isArray(v);
}

function bearerMatches(authHeader, expected) {
  if (!expected) return true;
  if (typeof authHeader !== "string" || !authHeader.startsWith("Bearer ")) return false;
  const a = Buffer.from(authHeader.slice(7));
  const b = Buffer.from(expected);
  return a.length === b.length && timingSafeEqual(a, b);
}

export function buildPrompt({ holdId, stage }) {
  return `Review hold ${holdId} at stage ${stage}. Use your tools, then reply with JSON only in the hold-desk-recommendation/v1 shape.`;
}

export function a2aRequest(prompt) {
  return {
    jsonrpc: "2.0", id: randomUUID(), method: "message/send",
    params: { message: { kind: "message", messageId: randomUUID(), role: "user", parts: [{ kind: "text", text: prompt }] } },
  };
}

// The agent's answer is the last text part of the task artifacts, the task status message, or a plain message.
export function extractText(result) {
  if (!result || typeof result !== "object") return "";
  const texts = (parts) => (Array.isArray(parts) ? parts : []).filter((p) => p && p.kind === "text" && typeof p.text === "string").map((p) => p.text);
  const fromArtifacts = (Array.isArray(result.artifacts) ? result.artifacts : []).flatMap((a) => texts(a.parts));
  if (fromArtifacts.length) return fromArtifacts[fromArtifacts.length - 1];
  const fromStatus = texts(result.status?.message?.parts);
  if (fromStatus.length) return fromStatus[fromStatus.length - 1];
  const fromMessage = texts(result.parts);
  return fromMessage.length ? fromMessage[fromMessage.length - 1] : "";
}

export function parseRecommendation(text) {
  const body = text.trim().replace(/^```(?:json)?\s*/i, "").replace(/\s*```$/, "");
  let r;
  try { r = JSON.parse(body); } catch { throw new Error("agent reply is not JSON"); }
  if (!r || !RECOMMENDATIONS.includes(r.recommendation)) throw new Error("agent returned an invalid recommendation");
  if (typeof r.rationale !== "string" || !r.rationale) throw new Error("agent returned no rationale");
  return { recommendation: r.recommendation, rationale: r.rationale.slice(0, 2000), evidence: Array.isArray(r.evidence) ? r.evidence.slice(0, 20) : [] };
}

export async function recommend({ holdId, stage, correlationId }, { endpoint, stages, fetchImpl = fetch, timeoutMs = 90000 }) {
  if (typeof holdId !== "string" || !HOLD_ID.test(holdId)) throw Object.assign(new Error("holdId is invalid"), { status: 400 });
  if (!stages.includes(stage)) throw Object.assign(new Error(`stage ${stage} is not configured`), { status: 400 });
  const headers = { "content-type": "application/json" };
  if (typeof correlationId === "string" && CORR_ID.test(correlationId)) headers["x-correlation-id"] = correlationId;
  const r = await fetchImpl(endpoint, {
    method: "POST", headers,
    body: JSON.stringify(a2aRequest(buildPrompt({ holdId, stage }))), signal: AbortSignal.timeout(timeoutMs),
  });
  if (!r.ok) throw new Error(`kagent responded ${r.status}`);
  const msg = await r.json();
  if (msg.error) throw new Error(`kagent error: ${String(msg.error.message || msg.error.code).slice(0, 200)}`);
  return parseRecommendation(extractText(msg.result));
}

export function createServer(opts) {
  const authToken = opts.authToken || "";
  return http.createServer(async (req, res) => {
    const send = (code, body) => {
      res.writeHead(code, {
        "content-type": "application/json",
        "x-content-type-options": "nosniff",
        "cache-control": "no-store",
      });
      res.end(JSON.stringify(body));
    };
    if (req.method === "GET" && req.url === "/healthz") return send(200, { ok: true });
    if (req.method !== "POST" || req.url !== "/v1/recommend") return send(404, { error: "not found" });
    if (!bearerMatches(req.headers.authorization, authToken)) return send(401, { error: "unauthorized" });
    let raw = "";
    for await (const chunk of req) { raw += chunk; if (raw.length > 4096) return send(413, { error: "body too large" }); }
    let input;
    try { input = JSON.parse(raw); } catch { return send(400, { error: "body is not JSON" }); }
    if (!isPlainObject(input)) return send(400, { error: "body must be a JSON object" });
    const rawCorr = req.headers["x-correlation-id"];
    const correlationId = typeof rawCorr === "string" && CORR_ID.test(rawCorr) ? rawCorr : undefined;
    try { send(200, await recommend({ ...input, correlationId }, opts)); }
    catch (e) { send(e.status || 502, { error: e.status ? String(e.message).slice(0, 300) : "upstream agent error" }); }
  });
}

// A ConfigMap mount is a symlink: node reports the resolved path in import.meta.url but the link in argv[1],
// so compare real paths or the server never starts in the pod.
const isMain = (() => { try { return fileURLToPath(import.meta.url) === realpathSync(process.argv[1]); } catch { return false; } })();
if (isMain) {
  const env = process.env;
  const endpoint = env.KAGENT_A2A_ENDPOINT;
  if (!endpoint) { console.error("KAGENT_A2A_ENDPOINT is required"); process.exit(1); }
  const appEnv = (env.APP_ENVIRONMENT || env.NODE_ENV || "local").toLowerCase();
  const authToken = env.BRIDGE_AUTH_TOKEN || "";
  if (appEnv !== "local" && appEnv !== "test" && !authToken) {
    console.error("BRIDGE_AUTH_TOKEN is required outside local");
    process.exit(1);
  }
  const stages = (env.STAGES || "credit,pricing").split(",").map((s) => s.trim()).filter(Boolean);
  const port = Number(env.PORT || 8080);
  const server = createServer({ endpoint, stages, authToken, timeoutMs: Number(env.TIMEOUT_MS || 90000) });
  server.listen(port, "0.0.0.0", () => console.log(JSON.stringify({ msg: "agent-bridge listening", port, stages })));
  for (const sig of ["SIGTERM", "SIGINT"]) process.on(sig, () => server.close(() => process.exit(0)));
}
