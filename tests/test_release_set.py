import copy, os, sys, unittest
import yaml
sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "scripts"))
import check_release_set as c  # noqa: E402

BASE = yaml.safe_load(open(os.path.join(os.path.dirname(__file__), "..", "releases", "hold-desk.yaml")))
D1, D2 = "sha256:" + "1" * 64, "sha256:" + "2" * 64

def promoted(digest=D1):
    rs = copy.deepcopy(BASE)
    block = {s["release"]: {"version": "0.1.0", "digest": digest} for s in rs["services"] if not s.get("optional")}
    rs["tiers"]["staging"] = block
    rs["tiers"]["production"] = copy.deepcopy(block)
    return rs

class T(unittest.TestCase):
    def test_committed_file_is_valid(self): self.assertEqual(c.check(BASE), [])
    def test_promoted_is_valid(self): self.assertEqual(c.check(promoted()), [])
    def test_placeholder_refused_above_local(self):
        rs = promoted(); rs["tiers"]["staging"]["erp-mock"]["digest"] = c.PLACEHOLDER; rs["tiers"]["production"] = copy.deepcopy(rs["tiers"]["staging"])
        self.assertTrue(any("placeholder" in e for e in c.check(rs)))
    def test_production_must_equal_staging(self):
        rs = promoted(); rs["tiers"]["production"]["erp-mock"]["digest"] = D2
        self.assertTrue(any("equal staging" in e for e in c.check(rs)))
    def test_missing_service_and_bad_version(self):
        rs = promoted(); del rs["tiers"]["staging"]["hold-desk-mcp"]; rs["tiers"]["staging"]["erp-mock"]["version"] = "v1"
        errs = c.check(rs); self.assertTrue(any("missing" in e for e in errs) and any("x.y.z" in e for e in errs))

    def test_optional_service_may_be_absent_but_not_placeholder(self):
        rs = promoted(); self.assertNotIn("litellm", rs["tiers"]["staging"])
        rs["tiers"]["staging"]["litellm"] = {"version": "0.1.0", "digest": c.PLACEHOLDER}; rs["tiers"]["production"] = copy.deepcopy(rs["tiers"]["staging"])
        self.assertTrue(any("placeholder" in e for e in c.check(rs)))

if __name__ == "__main__":
    unittest.main()
