import os, sys, tempfile, unittest
import yaml
sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "scripts"))
import sync_skill_prompts as s  # noqa: E402

def registry(d, enabled=True):
    os.makedirs(f"{d}/skills/credit"); os.makedirs(f"{d}/skills/pricing")
    open(f"{d}/stages.yaml", "w").write(f"stages:\n  - {{ name: credit, enabled: true, skill: sk-credit }}\n  - {{ name: pricing, enabled: {str(enabled).lower()}, skill: sk-pricing }}\n")
    for n in ("credit", "pricing"):
        open(f"{d}/skills/{n}/skill.yaml", "w").write(f"metadata: {{ name: sk-{n} }}\nspec: {{ prompt: prompt.md }}\n")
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

if __name__ == "__main__":
    unittest.main()
