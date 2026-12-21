import sys, unittest
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "scripts"))
import check_data_region as c

CHART = {"routes": [{"name": "default", "apiBase": "https://api.moonshot.ai/v1"}]}
def policy(region="eu", tiers=("local", "staging", "production"), allowed=("eu",)):
    return {"allowedRegions": list(allowed), "endpoints": {"api.moonshot.ai": {"region": region, "tiers": list(tiers)}}}
RS = {"tiers": {"staging": {"litellm": {}}, "production": {"litellm": {}}}}

class DataRegion(unittest.TestCase):
    def run_check(self, pol, rs=RS, check_all=False): return c.check(pol, CHART, rs, "/nonexistent", check_all)
    def test_allowed_endpoint_in_allowed_region_passes(self): self.assertEqual(self.run_check(policy()), [])
    def test_unverified_region_is_refused(self): self.assertTrue(self.run_check(policy(region="unverified")))
    def test_region_outside_allowed_list_is_refused(self): self.assertTrue(self.run_check(policy(region="us")))
    def test_endpoint_not_approved_for_tier_is_refused(self): self.assertTrue(self.run_check(policy(tiers=("local",))))
    def test_unlisted_endpoint_is_refused(self): self.assertTrue(self.run_check({"allowedRegions": ["eu"], "endpoints": {}}))
    def test_empty_allowed_regions_allows_nothing(self): self.assertTrue(self.run_check(policy(allowed=())))
    def test_tier_without_litellm_is_not_checked(self): self.assertEqual(self.run_check(policy(region="unverified"), {"tiers": {"staging": {}, "production": {}}}), [])
    def test_all_flag_checks_every_tier(self): self.assertTrue(self.run_check(policy(region="unverified"), {"tiers": {}}, check_all=True))
    def test_shipped_policy_is_consistent(self):
        import yaml
        root = Path(__file__).resolve().parent.parent
        self.assertEqual(c.check(yaml.safe_load(open(root / "policy/data-region.yaml")), yaml.safe_load(open(root / "charts/litellm/values.yaml")), yaml.safe_load(open(root / "releases/hold-desk.yaml")), str(root / "values")), [])
        # and the shipped policy refuses the default provider in staging/production if someone promotes litellm
        self.assertTrue(c.check(yaml.safe_load(open(root / "policy/data-region.yaml")), yaml.safe_load(open(root / "charts/litellm/values.yaml")), yaml.safe_load(open(root / "releases/hold-desk.yaml")), str(root / "values"), True))
if __name__ == "__main__": unittest.main()
