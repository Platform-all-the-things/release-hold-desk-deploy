#!/usr/bin/env python3
"""Print shell assignments for scripts/install.sh from the release set. Usage: release_set_env.py <tier>"""
import shlex, sys
import yaml

rs = yaml.safe_load(open("releases/hold-desk.yaml"))
tier = sys.argv[1]
t = rs["tiers"].get(tier) or {}
if not t:
    sys.exit(f"tier {tier} has no promoted release set yet")
svcs = " ".join(f"{s['release']}|{s['chart']}|{t[s['release']]['version']}|{t[s['release']]['digest']}" for s in rs["services"])
print(f"REGISTRY={shlex.quote(rs['chartRegistry'])}")
print(f"NAMESPACE={shlex.quote(rs["namespace"])}")
print(f"SERVICES={shlex.quote(svcs)}")
