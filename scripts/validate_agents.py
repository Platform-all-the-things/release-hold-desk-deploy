#!/usr/bin/env python3
"""Offline check (used for agents/*.yaml against the pinned kagent CRDs): validate example manifests against CRD openAPIV3 schemas (from `helm template` output).
Usage: validate-crd.py <crds-rendered.yaml> <manifests.yaml>   (needs jsonschema, pyyaml)"""
import sys, json, yaml, jsonschema
crds = {}
for d in yaml.safe_load_all(open(sys.argv[1])):
    if d and d.get("kind") == "CustomResourceDefinition":
        for v in d["spec"]["versions"]:
            crds[(d["spec"]["group"], d["spec"]["names"]["kind"], v["name"])] = json.loads(json.dumps(v["schema"]["openAPIV3Schema"]).replace("[:space:]", "\\\\s"))  # POSIX class -> Python regex
rc = 0
for d in yaml.safe_load_all(open(sys.argv[2])):
    if not d: continue
    g, _, v = d["apiVersion"].partition("/")
    s = crds.get((g, d["kind"], v))
    if s is None: print(f"NO-SCHEMA {d['kind']}/{d['metadata']['name']}"); rc = 1; continue
    errs = list(jsonschema.Draft7Validator(s).iter_errors(d))
    print(("OK   " if not errs else "FAIL ") + f"{d['kind']}/{d['metadata']['name']}")
    for e in errs: print("   ", "/".join(map(str, e.path)), e.message[:200]); rc = 1
sys.exit(rc)
