#!/usr/bin/env python3
"""Generate the umbrella chart's per-tier values and check its dependency versions against the release set.

  build_umbrella.py check          fail if umbrella/hold-desk/Chart.yaml dependency versions differ from the local tier of releases/hold-desk.yaml
  build_umbrella.py values <tier>  print values for the umbrella: each service's values/<tier>/<service>.yaml nested under its chart name,
                                   with the release set's image digest for that tier.
                                   Set GRANTS=1 (opt-in) to merge overlays/mcp-grants.yaml for hold-desk-mcp (requires chart >= 0.1.2).
"""
import os
import sys
import yaml

RS = yaml.safe_load(open("releases/hold-desk.yaml"))
CHART = yaml.safe_load(open("umbrella/hold-desk/Chart.yaml"))
EXTRA = {"hold-desk-network": "0.1.1"}   # chart built in this repo, not a release-set service
MIN_GRANTS_CHART_VERSION = (0, 1, 2)


def _parse_semver(ver):
    parts = str(ver).split("-", 1)[0].split(".")
    if len(parts) != 3 or not all(p.isdigit() for p in parts):
        raise SystemExit(f"FAIL mcp-grants: invalid hold-desk-mcp chart version {ver!r}")
    return tuple(int(p) for p in parts)


def versions(tier):
    t = RS["tiers"].get(tier) or {}
    v = {s["chart"]: t[s["release"]]["version"] for s in RS["services"] if s["release"] in t}
    v.update(EXTRA)
    return v

def check():
    errs = []
    want = versions("local")
    for d in CHART["dependencies"]:
        if want.get(d["name"]) != d["version"]:
            errs.append(f"{d['name']}: umbrella says {d['version']}, release set says {want.get(d['name'])}")
    for e in errs: print("FAIL umbrella", e)
    print("umbrella:", "FAIL" if errs else "ok"); return 1 if errs else 0

def values(tier, grants=None, rs=None):
    if rs is None:
        rs = RS
    if grants is None:
        grants = os.environ.get("GRANTS") == "1"
    t = rs["tiers"].get(tier) or {}
    if not t: sys.exit(f"tier {tier} has no promoted release set yet")
    out = {"global": {"environment": tier}}
    for s in rs["services"]:
        if s["release"] not in t: continue
        try: v = yaml.safe_load(open(f"values/{tier}/{s['release']}.yaml")) or {}
        except FileNotFoundError: v = {}
        v = {k: x for k, x in v.items() if k != "global"}
        if grants and s["release"] == "hold-desk-mcp":
            ver = t[s["release"]]["version"]
            if _parse_semver(ver) < MIN_GRANTS_CHART_VERSION:
                raise SystemExit(
                    f"FAIL mcp-grants: hold-desk-mcp chart {ver} in tier '{tier}' lacks "
                    "templates/grants-configmap.yaml (requires >= 0.1.2 from release-hold-desk-mcp#7); "
                    "unset GRANTS or promote a newer hold-desk-mcp chart release"
                )
            with open("overlays/mcp-grants.yaml", encoding="utf-8") as fh:
                grants_overlay = yaml.safe_load(fh) or {}
            v.update(grants_overlay)
        v.setdefault("image", {})["digest"] = t[s["release"]]["digest"]
        out[s["chart"]] = v
    try: net = yaml.safe_load(open(f"values/{tier}/hold-desk-network.yaml")) or {}
    except FileNotFoundError: net = {}
    out["hold-desk-network"] = {k: x for k, x in net.items() if k != "global"}
    return out

if __name__ == "__main__":
    if sys.argv[1:2] == ["check"]: sys.exit(check())
    if sys.argv[1:2] == ["values"]: print(yaml.safe_dump(values(sys.argv[2]), sort_keys=True), end=""); sys.exit(0)
    sys.exit(__doc__)
