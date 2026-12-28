#!/usr/bin/env python3
"""Verify LiteLLM FinOps virtual-key max_budget enforcement and Prometheus callbacks (Row 18).

Checks:
  1. Generate a virtual key with a tight max_budget (0.15 USD) via /key/generate.
  2. Call /v1/chat/completions with the virtual key -> succeeds (HTTP 200) against fake provider.
  3. Poll /key/info until spend exceeds max_budget (async spend flush committed).
  4. Scrape /metrics -> assert Prometheus callback emitted litellm_* metrics.
  5. Negative: call /v1/chat/completions again with the exhausted virtual key -> refused (HTTP 429 or budget error).
  6. Negative: call /v1/chat/completions with an invalid key -> refused (HTTP 401).
"""

from __future__ import annotations

import argparse
import json
import sys
import time
import urllib.error
import urllib.request


def http_json(
    url: str,
    method: str = "GET",
    headers: dict[str, str] | None = None,
    payload: dict | None = None,
    timeout: float = 15.0,
) -> tuple[int, str]:
    data = json.dumps(payload).encode("utf-8") if payload is not None else None
    req_headers = dict(headers or {})
    if data is not None:
        req_headers.setdefault("Content-Type", "application/json")
    req = urllib.request.Request(url, data=data, headers=req_headers, method=method)
    try:
        # nosemgrep: python.lang.security.audit.dynamic-urllib-use-detected.dynamic-urllib-use-detected -- test helper; the URL is the port-forwarded LiteLLM address passed in by the test script, never user input
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return resp.status, resp.read().decode("utf-8", errors="replace")
    except urllib.error.HTTPError as err:
        return err.code, err.read().decode("utf-8", errors="replace")


def verify_finops(
    base_url: str,
    master_key: str,
    model: str = "default",
    max_budget: float = 0.15,
    poll_seconds: float = 30.0,
) -> dict:
    base = base_url.rstrip("/")
    master_headers = {"Authorization": f"Bearer {master_key}"}

    # 1. Create virtual key with tight max_budget
    status, body = http_json(
        f"{base}/key/generate",
        method="POST",
        headers=master_headers,
        payload={
            "max_budget": max_budget,
            "budget_duration": "1d",
            "key_alias": f"finops-ci-{int(time.time())}",
        },
    )
    if status != 200:
        raise RuntimeError(f"/key/generate failed: HTTP {status} {body}")
    vkey = json.loads(body).get("key")
    if not vkey:
        raise RuntimeError(f"/key/generate returned no key: {body}")

    vkey_headers = {"Authorization": f"Bearer {vkey}"}
    chat_payload = {
        "model": model,
        "messages": [{"role": "user", "content": "Review hold H-1001"}],
    }

    # 2. First call within budget must succeed
    status1, body1 = http_json(
        f"{base}/v1/chat/completions",
        method="POST",
        headers=vkey_headers,
        payload=chat_payload,
    )
    if status1 != 200:
        raise RuntimeError(f"first call within budget failed: HTTP {status1} {body1}")

    # 3. Poll /key/info until async spend accounting exceeds max_budget
    spend = 0.0
    deadline = time.monotonic() + poll_seconds
    while time.monotonic() < deadline:
        st_info, info_body = http_json(
            f"{base}/key/info?key={vkey}",
            method="GET",
            headers=master_headers,
        )
        if st_info == 200:
            parsed = json.loads(info_body)
            info = parsed.get("info", parsed)
            spend = float(info.get("spend") or 0.0)
            if spend >= max_budget:
                break
        time.sleep(1.0)
    if spend < max_budget:
        raise RuntimeError(
            f"virtual key spend did not reach max_budget ({max_budget}): spend={spend}"
        )

    # 4. Scrape /metrics and assert Prometheus callback metrics are present
    st_m, metrics_text = http_json(f"{base}/metrics", method="GET", headers=master_headers)
    if st_m != 200:
        raise RuntimeError(f"GET /metrics failed: HTTP {st_m}")
    litellm_lines = [
        line
        for line in metrics_text.splitlines()
        if line and not line.startswith("#") and line.startswith("litellm_")
    ]
    if not litellm_lines:
        raise RuntimeError("Prometheus /metrics contains no litellm_* callback series")

    # 5. Negative: call after budget is exhausted must be refused (HTTP 429 or budget error)
    status2, body2 = http_json(
        f"{base}/v1/chat/completions",
        method="POST",
        headers=vkey_headers,
        payload=chat_payload,
    )
    is_budget_refusal = status2 == 429 or (
        status2 in (400, 402, 403, 422) and "budget" in body2.lower()
    )
    if not is_budget_refusal:
        raise RuntimeError(
            f"expected budget exhaustion refusal (HTTP 429 or budget error), got HTTP {status2}: {body2}"
        )

    # 6. Negative: invalid key must be refused with HTTP 401
    status_bad, body_bad = http_json(
        f"{base}/v1/chat/completions",
        method="POST",
        headers={"Authorization": "Bearer sk-invalid-key-000"},
        payload=chat_payload,
    )
    if status_bad != 401:
        raise RuntimeError(f"expected HTTP 401 for invalid key, got HTTP {status_bad}: {body_bad}")

    return {
        "status": "ok",
        "spend": spend,
        "max_budget": max_budget,
        "prometheus_series_count": len(litellm_lines),
        "budget_refusal_status": status2,
        "invalid_key_status": status_bad,
    }


def main(argv: list[str] | None = None) -> int:
    import os

    parser = argparse.ArgumentParser(description="Verify LiteLLM FinOps budgets and Prometheus callbacks")
    parser.add_argument("--base-url", required=True)
    parser.add_argument("--master-key", default="", help="Prefer LITELLM_MASTER_KEY env var to avoid exposing secrets in argv")
    parser.add_argument("--model", default="default")
    parser.add_argument("--max-budget", type=float, default=0.15)
    parser.add_argument("--poll-seconds", type=float, default=30.0)
    args = parser.parse_args(argv)
    master_key = args.master_key or os.environ.get("LITELLM_MASTER_KEY", "")
    if not master_key:
        print("ERROR: LITELLM_MASTER_KEY env var (or --master-key) is required", file=sys.stderr)
        return 2
    try:
        res = verify_finops(
            base_url=args.base_url,
            master_key=master_key,
            model=args.model,
            max_budget=args.max_budget,
            poll_seconds=args.poll_seconds,
        )
        print(json.dumps(res, sort_keys=True))
        return 0
    except Exception as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
