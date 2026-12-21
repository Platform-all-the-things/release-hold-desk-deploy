#!/usr/bin/env python3
"""Every *_URL env var in a rendered Deployment must name a Service in the same release set."""
import glob, re, sys
import yaml

out = sys.argv[1]
docs = [d for f in glob.glob(f"{out}/*.yaml") for d in yaml.safe_load_all(open(f)) if d]
services = {d["metadata"]["name"] for d in docs if d["kind"] == "Service"}
bad = []
for d in docs:
    if d["kind"] != "Deployment": continue
    for c in d["spec"]["template"]["spec"]["containers"]:
        for e in c.get("env", []):
            if e["name"].endswith("_URL") and "value" in e:  # valueFrom (secret) entries are not wiring
                host = re.sub(r"^https?://", "", e["value"]).split("/")[0].split(":")[0]
                if host not in services: bad.append(f"{d['metadata']['name']}: {e['name']}={e['value']} has no matching Service")
for b in sorted(set(bad)): print("FAIL wiring", b)
print("wiring:", "FAIL" if bad else "ok")
sys.exit(1 if bad else 0)
