#!/usr/bin/env python3
"""Data-region rule: in staging and production every LiteLLM route must point at an endpoint listed in policy/data-region.yaml
for that tier whose verified region is one of allowedRegions. local is unrestricted. A tier is only checked when the release set
installs litellm there (its tiers.<tier> block names litellm), unless --all is given.

Usage: check_data_region.py [--policy FILE] [--chart-values FILE] [--release-set FILE] [--values-dir DIR] [--all]
"""
import argparse, sys
from urllib.parse import urlparse
import yaml

def routes_for(chart_values, tier_values):
    r = (tier_values or {}).get("routes")
    return r if r is not None else (chart_values or {}).get("routes", [])

def check(policy, chart_values, release_set, values_dir, check_all=False):
    errors = []
    allowed = set(policy.get("allowedRegions") or [])
    endpoints = policy.get("endpoints") or {}
    for tier in ("staging", "production"):
        if not check_all and "litellm" not in (release_set.get("tiers", {}).get(tier) or {}): continue
        try: tier_values = yaml.safe_load(open(f"{values_dir}/{tier}/litellm.yaml")) or {}
        except FileNotFoundError: tier_values = {}
        for route in routes_for(chart_values, tier_values):
            parsed = urlparse(route.get("apiBase", ""))
            host = parsed.hostname
            if parsed.scheme != "https":
                errors.append(f"{tier}: route {route.get('name')} must use https scheme")
                continue
            if not host: errors.append(f"{tier}: route {route.get('name')} has no apiBase host"); continue
            ep = endpoints.get(host)
            if ep is None: errors.append(f"{tier}: {host} is not listed in the data-region policy"); continue
            ep_tiers = ep.get("tiers") or []
            if not ep_tiers or tier not in ep_tiers: errors.append(f"{tier}: {host} is not approved for {tier}"); continue
            if ep.get("region") not in allowed: errors.append(f"{tier}: {host} region {ep.get('region')!r} is not in allowedRegions {sorted(allowed)}")
    return errors

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--policy", default="policy/data-region.yaml"); ap.add_argument("--chart-values", default="charts/litellm/values.yaml")
    ap.add_argument("--release-set", default="releases/hold-desk.yaml"); ap.add_argument("--values-dir", default="values"); ap.add_argument("--all", action="store_true")
    a = ap.parse_args()
    errors = check(yaml.safe_load(open(a.policy)), yaml.safe_load(open(a.chart_values)), yaml.safe_load(open(a.release_set)), a.values_dir, a.all)
    for e in errors: print("FAIL data-region", e)
    print("data-region:", "FAIL" if errors else "ok"); return 1 if errors else 0

if __name__ == "__main__": sys.exit(main())
