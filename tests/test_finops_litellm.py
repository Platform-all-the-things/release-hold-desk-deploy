import http.server
import json
import sys
import threading
import unittest
import urllib.parse
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
import verify_finops_litellm  # noqa: E402


class FakeLiteLLMProxy:
    """In-process LiteLLM budget + Prometheus callback stand-in for unit tests."""

    def __init__(self, enforce_budget: bool = True, emit_prometheus: bool = True) -> None:
        self.enforce_budget = enforce_budget
        self.emit_prometheus = emit_prometheus
        self.master_key = "sk-unit-master"
        self.keys: dict[str, dict] = {}
        self.requests_total = 0
        self.spend_total = 0.0
        self._server = self._build()
        self.port = self._server.server_address[1]
        self._thread = threading.Thread(target=self._server.serve_forever, daemon=True)
        self._thread.start()

    def _build(self) -> http.server.ThreadingHTTPServer:
        parent = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, format, *args):  # noqa: A002
                pass

            def _send(self, code: int, payload: object, content_type: str = "application/json") -> None:
                raw = payload.encode("utf-8") if isinstance(payload, str) else json.dumps(payload).encode("utf-8")
                self.send_response(code)
                self.send_header("Content-Type", content_type)
                self.end_headers()
                self.wfile.write(raw)

            def do_GET(self):  # noqa: N802
                parsed = urllib.parse.urlparse(self.path)
                if parsed.path == "/metrics":
                    if parent.emit_prometheus:
                        body = (
                            f'litellm_proxy_total_requests_metric{{model="default"}} {parent.requests_total}\n'
                            f'litellm_spend_metric{{model="default"}} {parent.spend_total}\n'
                        )
                    else:
                        body = "# no litellm metrics\n"
                    self._send(200, body, "text/plain")
                    return
                if parsed.path == "/key/info":
                    if self.headers.get("Authorization") != f"Bearer {parent.master_key}":
                        self._send(401, {"error": "unauthorized"})
                        return
                    key = urllib.parse.parse_qs(parsed.query).get("key", [""])[0]
                    info = parent.keys.get(key)
                    if not info:
                        self._send(404, {"error": "not found"})
                        return
                    self._send(200, {"key": key, "info": info})
                    return
                self._send(404, {"error": "not found"})

            def do_POST(self):  # noqa: N802
                length = int(self.headers.get("Content-Length", "0"))
                body = json.loads(self.rfile.read(length).decode("utf-8")) if length else {}
                auth = self.headers.get("Authorization", "")

                if self.path == "/key/generate":
                    if auth != f"Bearer {parent.master_key}":
                        self._send(401, {"error": "unauthorized"})
                        return
                    vkey = f"sk-virt-{len(parent.keys) + 1}"
                    parent.keys[vkey] = {
                        "max_budget": float(body.get("max_budget", 1.0)),
                        "spend": 0.0,
                    }
                    self._send(200, {"key": vkey})
                    return

                if self.path == "/v1/chat/completions":
                    token = auth.removeprefix("Bearer ").strip()
                    info = parent.keys.get(token)
                    if not info:
                        self._send(401, {"error": "invalid api key"})
                        return
                    if parent.enforce_budget and info["spend"] >= info["max_budget"]:
                        self._send(400, {"error": {"message": "Budget has been exceeded! Current cost: 0.20"}})
                        return
                    info["spend"] += 0.20
                    parent.requests_total += 1
                    parent.spend_total += 0.20
                    self._send(
                        200,
                        {
                            "id": "chatcmpl-unit",
                            "choices": [{"message": {"role": "assistant", "content": "{}"}}],
                            "usage": {"prompt_tokens": 100, "completion_tokens": 100, "total_tokens": 200},
                        },
                    )
                    return

                self._send(404, {"error": "not found"})

        return http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)

    def close(self) -> None:
        self._server.shutdown()
        self._server.server_close()


class FinOpsLiteLLMTests(unittest.TestCase):
    def test_verify_finops_passes_when_budget_and_prometheus_enforced(self):
        proxy = FakeLiteLLMProxy(enforce_budget=True, emit_prometheus=True)
        try:
            res = verify_finops_litellm.verify_finops(
                base_url=f"http://127.0.0.1:{proxy.port}",
                master_key=proxy.master_key,
                max_budget=0.15,
                poll_seconds=5.0,
            )
            self.assertEqual(res["status"], "ok")
            self.assertGreaterEqual(res["spend"], 0.15)
            self.assertGreaterEqual(res["prometheus_series_count"], 1)
            self.assertEqual(res["invalid_key_status"], 401)
        finally:
            proxy.close()

    def test_negative_missing_budget_enforcement_fails_verifier(self):
        proxy = FakeLiteLLMProxy(enforce_budget=False, emit_prometheus=True)
        try:
            with self.assertRaisesRegex(RuntimeError, "expected budget exhaustion refusal"):
                verify_finops_litellm.verify_finops(
                    base_url=f"http://127.0.0.1:{proxy.port}",
                    master_key=proxy.master_key,
                    max_budget=0.15,
                    poll_seconds=5.0,
                )
        finally:
            proxy.close()

    def test_negative_missing_prometheus_callback_fails_verifier(self):
        proxy = FakeLiteLLMProxy(enforce_budget=True, emit_prometheus=False)
        try:
            with self.assertRaisesRegex(RuntimeError, "no litellm_\\* callback series"):
                verify_finops_litellm.verify_finops(
                    base_url=f"http://127.0.0.1:{proxy.port}",
                    master_key=proxy.master_key,
                    max_budget=0.15,
                    poll_seconds=5.0,
                )
        finally:
            proxy.close()


if __name__ == "__main__":
    unittest.main()
