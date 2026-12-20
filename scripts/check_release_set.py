#!/usr/bin/env python3
"""Check the release set: semver versions, sha256 digests, no placeholders above local,
every service present in a filled tier, and production equal to staging.
Usage: check_release_set.py [releases/hold-desk.yaml]"""
import re, sys
import yaml

SEMVER = re.compile(r"^\d+\.\d+\.\d+$")
DIGEST = re.compile(r"^sha256:[a-f0-9]{64}$")
PLACEHOLDER = "sha256:" + "0" * 64

def check(rs):
    errs = []
    names = [s["release"] for s in rs["services"]]
    required = [s["release"] for s in rs["services"] if not s.get("optional")]
    tiers = rs.get("tiers", {})
    for tier in ("local", "staging", "production"):
        if tier not in tiers: errs.append(f"tier {tier} missing"); continue
        t = tiers[tier] or {}
        if tier != "local" and not t:
            continue  # not promoted yet
        for n in names:
            e = t.get(n)
            if not e and n not in required: continue
            if not e: errs.append(f"{tier}: {n} missing"); continue
            if not SEMVER.match(str(e.get("version", ""))): errs.append(f"{tier}/{n}: version must be x.y.z")
            d = str(e.get("digest", ""))
            if not DIGEST.match(d): errs.append(f"{tier}/{n}: digest must be sha256:<64 hex>")
            elif tier != "local" and d == PLACEHOLDER: errs.append(f"{tier}/{n}: placeholder digest is only allowed in local")
        for n in t:
            if n not in names: errs.append(f"{tier}: unknown service {n}")
    if tiers.get("production") and tiers["production"] != tiers.get("staging"):
        errs.append("production must equal staging (promote the same artifacts, do not rebuild)")
    return errs

if __name__ == "__main__":
    path = sys.argv[1] if len(sys.argv) > 1 else "releases/hold-desk.yaml"
    errs = check(yaml.safe_load(open(path)))
    for e in errs: print("FAIL", e)
    print("release-set:", "FAIL" if errs else "ok")
    sys.exit(1 if errs else 0)
