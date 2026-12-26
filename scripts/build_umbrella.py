#!/usr/bin/env python3
"""Generate the umbrella chart's per-tier values and check its dependency versions against the release set.

  build_umbrella.py check          fail if umbrella/hold-desk/Chart.yaml dependency versions differ from the local tier of releases/hold-desk.yaml
  build_umbrella.py values <tier>  print values for the umbrella: each service's values/<tier>/<service>.yaml nested under its chart name,
                                   with the release set's image digest for that tier
"""
import sys
import yaml

RS = yaml.safe_load(open("releases/hold-desk.yaml"))
CHART = yaml.safe_load(open("umbrella/hold-desk/Chart.yaml"))
EXTRA = {"hold-desk-network": "0.1.1"}   # chart built in this repo, not a release-set service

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

def values(tier):
    t = RS["tiers"].get(tier) or {}
    if not t: sys.exit(f"tier {tier} has no promoted release set yet")
    out = {"global": {"environment": tier}}
    for s in RS["services"]:
        if s["release"] not in t: continue
        try: v = yaml.safe_load(open(f"values/{tier}/{s['release']}.yaml")) or {}
        except FileNotFoundError: v = {}
        v = {k: x for k, x in v.items() if k != "global"}
        if s["release"] == "hold-desk-mcp":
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
