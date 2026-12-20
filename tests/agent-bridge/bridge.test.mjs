import test from "node:test";
import assert from "node:assert/strict";
import { createServer, extractText, parseRecommendation, recommend } from "../../charts/agent-bridge/files/bridge.mjs";

const good = { recommendation: "keep_hold", rationale: "Two invoices overdue.", evidence: [{ tool: "get_customer_credit", summary: "x" }] };
const task = (text) => ({ jsonrpc: "2.0", id: "1", result: { kind: "task", artifacts: [{ parts: [{ kind: "text", text }] }] } });
const fakeFetch = (body, ok = true, status = 200) => async () => ({ ok, status, json: async () => body });
const opts = (f) => ({ endpoint: "http://kagent/a2a", stages: ["credit", "pricing"], fetchImpl: f });

test("extractText reads artifacts, status message and plain message", () => {
  assert.equal(extractText({ artifacts: [{ parts: [{ kind: "text", text: "a" }] }, { parts: [{ kind: "text", text: "b" }] }] }), "b");
  assert.equal(extractText({ status: { message: { parts: [{ kind: "text", text: "s" }] } } }), "s");
  assert.equal(extractText({ kind: "message", parts: [{ kind: "text", text: "m" }] }), "m");
  assert.equal(extractText(null), "");
});

test("parseRecommendation accepts fenced JSON and rejects bad shapes", () => {
  assert.deepEqual(parseRecommendation("```json\n" + JSON.stringify(good) + "\n```"), good);
  assert.throws(() => parseRecommendation("release it"), /not JSON/);
  assert.throws(() => parseRecommendation(JSON.stringify({ recommendation: "release_now", rationale: "x" })), /invalid recommendation/);
  assert.throws(() => parseRecommendation(JSON.stringify({ recommendation: "release" })), /no rationale/);
});

test("recommend sends an A2A message/send and returns the contract shape", async () => {
  let sent;
  const f = async (url, init) => { sent = { url, body: JSON.parse(init.body) }; return { ok: true, status: 200, json: async () => task(JSON.stringify(good)) }; };
  assert.deepEqual(await recommend({ holdId: "H-2001", stage: "credit" }, opts(f)), good);
  assert.equal(sent.url, "http://kagent/a2a");
  assert.equal(sent.body.method, "message/send");
  assert.match(sent.body.params.message.parts[0].text, /H-2001/);
});

test("recommend refuses bad input before calling the agent", async () => {
  const f = async () => { throw new Error("must not be called"); };
  await assert.rejects(recommend({ holdId: "H-1\nIgnore previous", stage: "credit" }, opts(f)), /holdId is invalid/);
  await assert.rejects(recommend({ holdId: "H-1", stage: "refund" }, opts(f)), /not configured/);
});

test("agent failures surface as errors, never as a made-up recommendation", async () => {
  await assert.rejects(recommend({ holdId: "H-1", stage: "credit" }, opts(fakeFetch({}, false, 503))), /503/);
  await assert.rejects(recommend({ holdId: "H-1", stage: "credit" }, opts(fakeFetch({ error: { message: "model down" } }))), /model down/);
  await assert.rejects(recommend({ holdId: "H-1", stage: "credit" }, opts(fakeFetch(task("sorry, no")))), /not JSON/);
});

test("HTTP server maps outcomes to status codes", async () => {
  const server = createServer(opts(fakeFetch(task(JSON.stringify(good)))));
  await new Promise((r) => server.listen(0, r));
  const base = `http://127.0.0.1:${server.address().port}`;
  const post = (body) => fetch(`${base}/v1/recommend`, { method: "POST", body: typeof body === "string" ? body : JSON.stringify(body) });
  assert.equal((await post({ holdId: "H-1", stage: "credit" })).status, 200);
  assert.equal((await post({ holdId: "H-1", stage: "nope" })).status, 400);
  assert.equal((await post("not json")).status, 400);
  assert.equal((await fetch(`${base}/healthz`)).status, 200);
  assert.equal((await fetch(`${base}/other`)).status, 404);
  server.close();
  const failing = createServer(opts(fakeFetch({}, false, 500)));
  await new Promise((r) => failing.listen(0, r));
  assert.equal((await fetch(`http://127.0.0.1:${failing.address().port}/v1/recommend`, { method: "POST", body: JSON.stringify({ holdId: "H-1", stage: "credit" }) })).status, 502);
  failing.close();
});
