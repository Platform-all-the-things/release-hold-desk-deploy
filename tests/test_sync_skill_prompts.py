import os, sys, tempfile, unittest
import yaml
sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "scripts"))
import sync_skill_prompts as s  # noqa: E402

def registry(d, enabled=True):
    os.makedirs(f"{d}/skills/credit"); os.makedirs(f"{d}/skills/pricing")
    open(f"{d}/stages.yaml", "w").write(f"stages:\n  - {{ name: credit, enabled: true, skill: sk-credit }}\n  - {{ name: pricing, enabled: {str(enabled).lower()}, skill: sk-pricing }}\n")
    for n in ("credit", "pricing"):
        open(f"{d}/skills/{n}/skill.yaml", "w").write(f"metadata: {{ name: sk-{n}, version: 0.1.0 }}\nspec:\n  prompt: prompt.md\n  tools: [get_hold]\n  context:\n    - {{ id: hold, tool: get_hold, args: {{ holdId: \"$holdId\" }} }}\n  guardrails: {{ maxToolCalls: 2 }}\n")
        open(f"{d}/skills/{n}/prompt.md", "w").write(f"# {n}\n\nLine two with `code` and: colon.\n")

class T(unittest.TestCase):
    def test_enabled_stages_only_and_roundtrip(self):
        with tempfile.TemporaryDirectory() as d:
            registry(d, enabled=False)
            out = yaml.safe_load(s.render(d))
            self.assertEqual(list(out["skillPrompts"]), ["credit"])
            self.assertEqual(out["skillPrompts"]["credit"], "# credit\n\nLine two with `code` and: colon.\n")
    def test_both_stages(self):
        with tempfile.TemporaryDirectory() as d:
            registry(d)
            self.assertEqual(sorted(yaml.safe_load(s.render(d))["skillPrompts"]), ["credit", "pricing"])



class ManifestTests(unittest.TestCase):
    def test_manifest_carries_grant_budget_context_and_checksum(self):
        import hashlib, json
        with tempfile.TemporaryDirectory() as reg:
            registry(reg)
            out = s.build(reg)
        self.assertEqual(sorted(out["skillManifests"]), ["credit", "pricing"])
        for stage, text in out["skillManifests"].items():
            m = json.loads(text)
            self.assertEqual(m["promptSha256"], hashlib.sha256(str(out["skillPrompts"][stage]).encode()).hexdigest())
            self.assertTrue(m["tools"] and m["maxToolCalls"] >= len(m["context"]))
            self.assertTrue(all(c["tool"] in m["tools"] for c in m["context"]))


if __name__ == "__main__":
    unittest.main()
