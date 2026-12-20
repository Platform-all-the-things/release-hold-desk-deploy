#!/usr/bin/env python3
"""AI-BOM for the Hold Desk release: a CycloneDX 1.6 JSON document listing every AI component that
shapes agent behaviour, so a release can be audited, signed and diffed.

Components
  machine-learning-model  each LiteLLM route (the model the platform calls, never a key)
  data (prompt)           each skill prompt, with the sha256 the backend verifies at startup
  data (dataset)          each skill's golden eval cases (needs the registry checkout)
  service                 the MCP tool server, with the tools each skill may call (the tool grant)
The output is deterministic: no timestamps, a serialNumber derived from the content.

  ai_bom.py generate --registry DIR [--out bom/ai-bom.cdx.json]
  ai_bom.py verify   --registry DIR [--bom bom/ai-bom.cdx.json]   exit 1 on any gap or drift
"""
import argparse, hashlib, json, os, sys, uuid
import yaml

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")
OVERLAY = os.path.join(ROOT, "overlays", "skill-prompts.yaml")
LITELLM = os.path.join(ROOT, "charts", "litellm", "values.yaml")
DEFAULT_BOM = os.path.join(ROOT, "bom", "ai-bom.cdx.json")


def sha256(b):
    return hashlib.sha256(b).hexdigest()


def load_inputs(registry):
    overlay = yaml.safe_load(open(OVERLAY))
    prompts, manifests = overlay["skillPrompts"], {k: json.loads(v) for k, v in overlay["skillManifests"].items()}
    routes = yaml.safe_load(open(LITELLM)).get("routes", [])
    catalogue = {t["name"]: t for t in yaml.safe_load(open(os.path.join(registry, "tools.yaml")))["tools"]}
    datasets = {}
    for stage in manifests:
        found = None
        for d in sorted(os.listdir(os.path.join(registry, "skills"))):
            sy = os.path.join(registry, "skills", d, "skill.yaml")
            if os.path.exists(sy) and yaml.safe_load(open(sy))["spec"]["stage"] == stage:
                found = os.path.join(registry, "skills", d, "examples.yaml")
        if found and os.path.exists(found):
            datasets[stage] = (found, open(found, "rb").read())
    return prompts, manifests, routes, catalogue, datasets


def build(registry):
    prompts, manifests, routes, catalogue, datasets = load_inputs(registry)
    comps, tools_by_skill = [], {}
    for r in routes:
        comps.append({
            "type": "machine-learning-model", "bom-ref": f"model:{r['name']}", "name": r["model"],
            "description": f"LiteLLM route '{r['name']}'. Provider key is a Secret, never part of this document.",
            "properties": [{"name": "litellm:route", "value": r["name"]}, {"name": "provider:apiBase", "value": r.get("apiBase", "")}],
        })
    for stage in sorted(manifests):
        m = manifests[stage]
        comps.append({
            "type": "data", "bom-ref": f"prompt:{m['name']}", "name": f"{m['name']} prompt", "version": m["version"],
            "hashes": [{"alg": "SHA-256", "content": m["promptSha256"]}],
            "data": [{"type": "source-code", "name": f"{stage} skill prompt", "contents": {"properties": [
                {"name": "maxToolCalls", "value": str(m["maxToolCalls"])},
                {"name": "toolGrant", "value": ",".join(sorted(m["tools"]))}]}}],
            "properties": [{"name": "stage", "value": stage}],
        })
        tools_by_skill[m["name"]] = sorted(m["tools"])
        if stage in datasets:
            path, raw = datasets[stage]
            comps.append({
                "type": "data", "bom-ref": f"dataset:{m['name']}", "name": f"{m['name']} golden eval cases",
                "hashes": [{"alg": "SHA-256", "content": sha256(raw)}],
                "data": [{"type": "dataset", "name": f"{stage} examples"}],
            })
    used = sorted({t for ts in tools_by_skill.values() for t in ts})
    services = [{
        "bom-ref": "service:hold-desk-mcp", "name": "hold-desk-mcp",
        "description": "MCP tool server over the mock ERP. It has no release tool by design.",
        "endpoints": ["http://hold-desk-mcp/mcp"],
        "properties": [{"name": f"tool:{t}", "value": "writes" if catalogue.get(t, {}).get("writes") else "read"} for t in used]
        + [{"name": f"grant:{s}", "value": ",".join(ts)} for s, ts in sorted(tools_by_skill.items())],
    }]
    doc = {
        "bomFormat": "CycloneDX", "specVersion": "1.6", "version": 1,
        "metadata": {"component": {"type": "application", "name": "hold-desk", "bom-ref": "app:hold-desk"},
                     "properties": [{"name": "bom:kind", "value": "AI-BOM"}]},
        "components": comps, "services": services,
    }
    doc["serialNumber"] = "urn:uuid:" + str(uuid.uuid5(uuid.NAMESPACE_URL, json.dumps(doc, sort_keys=True)))
    return doc


def check(registry, doc):
    """Return the list of gaps between the sources and a BOM document."""
    prompts, manifests, routes, catalogue, datasets = load_inputs(registry)
    errs, refs = [], {c.get("bom-ref"): c for c in doc.get("components", [])}
    for r in routes:
        if f"model:{r['name']}" not in refs: errs.append(f"model route {r['name']} ({r['model']}) missing from the BOM")
    for stage, m in manifests.items():
        text = prompts[stage].encode("utf-8")
        if sha256(text) != m["promptSha256"]: errs.append(f"{stage}: promptSha256 in the manifest does not match the prompt text")
        c = refs.get(f"prompt:{m['name']}")
        if not c: errs.append(f"skill {m['name']} missing from the BOM"); continue
        if c["hashes"][0]["content"] != sha256(text): errs.append(f"{m['name']}: BOM prompt hash differs from the prompt")
        if stage not in datasets: errs.append(f"{stage}: no golden eval dataset found in the registry")
        elif f"dataset:{m['name']}" not in refs: errs.append(f"dataset for {m['name']} missing from the BOM")
        elif refs[f"dataset:{m['name']}"]["hashes"][0]["content"] != sha256(datasets[stage][1]): errs.append(f"{m['name']}: BOM dataset hash differs from the registry")
        for t in m["tools"]:
            if t not in catalogue: errs.append(f"{m['name']}: tool {t} is not in the registry tool catalogue")
    svc = {p["name"] for s in doc.get("services", []) for p in s.get("properties", [])}
    for t in {t for m in manifests.values() for t in m["tools"]}:
        if f"tool:{t}" not in svc: errs.append(f"tool {t} missing from the BOM service")
    if doc != build(registry): errs.append("BOM differs from a fresh build (drift): regenerate it")
    return errs


def main(argv=None):
    ap = argparse.ArgumentParser()
    ap.add_argument("cmd", choices=["generate", "verify"])
    ap.add_argument("--registry", required=True)
    ap.add_argument("--out", "--bom", dest="bom", default=DEFAULT_BOM)
    a = ap.parse_args(argv)
    if a.cmd == "generate":
        os.makedirs(os.path.dirname(a.bom), exist_ok=True)
        open(a.bom, "w").write(json.dumps(build(a.registry), indent=2, sort_keys=True) + "\n")
        print("wrote", a.bom); return 0
    errs = check(a.registry, json.load(open(a.bom)))
    for e in errs: print("FAIL", e)
    print("ai-bom verify:", "FAIL" if errs else "ok")
    return 1 if errs else 0


if __name__ == "__main__":
    sys.exit(main())
