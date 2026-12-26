import json
import os
import sys
import tempfile
import unittest
import yaml

ROOT = os.path.join(os.path.dirname(__file__), "..")
sys.path.insert(0, os.path.join(ROOT, "scripts"))
import build_umbrella as bu  # noqa: E402
import sync_mcp_grants as smg  # noqa: E402


def make_registry(root, agent_enabled=True, tool_grants=None):
    os.makedirs(os.path.join(root, "skills", "credit"), exist_ok=True)
    os.makedirs(os.path.join(root, "skills", "pricing"), exist_ok=True)
    os.makedirs(os.path.join(root, "agents", "hold-desk-agent"), exist_ok=True)
    with open(os.path.join(root, "stages.yaml"), "w", encoding="utf-8") as fh:
        fh.write(
            "stages:\n"
            "  - { name: credit, enabled: true, skill: hold-desk-credit }\n"
            "  - { name: pricing, enabled: true, skill: hold-desk-pricing }\n"
        )
    with open(os.path.join(root, "skills", "credit", "skill.yaml"), "w", encoding="utf-8") as fh:
        fh.write(
            "metadata: { name: hold-desk-credit, version: 0.1.0 }\n"
            "spec:\n"
            "  stage: credit\n"
            "  tools: [get_hold, get_customer_credit, get_order, add_hold_note]\n"
        )
    with open(os.path.join(root, "skills", "pricing", "skill.yaml"), "w", encoding="utf-8") as fh:
        fh.write(
            "metadata: { name: hold-desk-pricing, version: 0.1.0 }\n"
            "spec:\n"
            "  stage: pricing\n"
            "  tools: [get_hold, get_order, add_hold_note]\n"
        )
    grants = tool_grants if tool_grants is not None else ["get_hold", "get_customer_credit", "get_order", "add_hold_note"]
    with open(os.path.join(root, "agents", "hold-desk-agent", "agent.yaml"), "w", encoding="utf-8") as fh:
        fh.write(
            "kind: Agent\n"
            "name: hold-desk-agent\n"
            f"enabled: {str(agent_enabled).lower()}\n"
            "skills:\n"
            "  - { name: hold-desk-credit, version: '0.x' }\n"
            "  - { name: hold-desk-pricing, version: '0.x' }\n"
            f"toolGrants: {json.dumps(grants)}\n"
        )


class SyncMcpGrantsTests(unittest.TestCase):
    def test_build_policy_matches_grants_file_schema(self):
        with tempfile.TemporaryDirectory() as d:
            make_registry(d, agent_enabled=True, tool_grants=["get_hold", "get_order"])
            policy = smg.build_policy(d)
            self.assertTrue(policy["stages"]["credit"]["enabled"])
            self.assertEqual(policy["stages"]["credit"]["skill"], "hold-desk-credit")
            self.assertEqual(policy["skills"]["hold-desk-credit"]["stage"], "credit")
            self.assertIn("get_customer_credit", policy["skills"]["hold-desk-credit"]["tools"])
            ag = policy["agents"]["hold-desk-agent"]
            self.assertTrue(ag["enabled"])
            self.assertIsNone(ag["stage"])
            self.assertEqual(ag["skills"], ["hold-desk-credit", "hold-desk-pricing"])
            self.assertEqual(ag["toolGrants"], ["get_hold", "get_order"])

    def test_disabled_agent_is_preserved(self):
        with tempfile.TemporaryDirectory() as d:
            make_registry(d, agent_enabled=False)
            policy = smg.build_policy(d)
            self.assertFalse(policy["agents"]["hold-desk-agent"]["enabled"])

    def test_check_passes_and_detects_drift(self):
        with tempfile.TemporaryDirectory() as d:
            reg = os.path.join(d, "reg")
            out = os.path.join(d, "mcp-grants.yaml")
            make_registry(reg)
            self.assertEqual(smg.main([reg, out]), 0)
            self.assertEqual(smg.main(["--check", reg, out]), 0)
            with open(out, "a", encoding="utf-8") as fh:
                fh.write("# drifted\n")
            self.assertEqual(smg.main(["--check", reg, out]), 1)

    def test_committed_overlay_mounts_without_subpath_and_carries_policy(self):
        overlay_path = os.path.join(ROOT, "overlays", "mcp-grants.yaml")
        with open(overlay_path, encoding="utf-8") as fh:
            doc = yaml.safe_load(fh)
        env = {e["name"]: e["value"] for e in doc["env"]}
        self.assertEqual(env["PORT"], "8080")
        self.assertEqual(env["ERP_URL"], "http://erp-mock")
        self.assertEqual(env["GRANTS_FILE"], "/grants/grants.json")
        self.assertEqual(doc["extraVolumes"], [{"name": "grants", "configMap": {"name": "hold-desk-mcp-grants"}}])
        mount = doc["extraVolumeMounts"][0]
        self.assertEqual(mount["mountPath"], "/grants")
        self.assertTrue(mount["readOnly"])
        self.assertNotIn("subPath", mount)

        policy = json.loads(doc["grantsPolicy"])
        self.assertIn("hold-desk-agent", policy["agents"])
        self.assertIn("hold-desk-credit", policy["skills"])
        self.assertIn("hold-desk-pricing", policy["skills"])
        self.assertIn("add_hold_note", policy["agents"]["hold-desk-agent"]["toolGrants"])

    def test_kagent_remote_mcp_server_sets_x_agent_name(self):
        path = os.path.join(ROOT, "agents", "hold-desk-agent.yaml")
        with open(path, encoding="utf-8") as fh:
            docs = [d for d in yaml.safe_load_all(fh) if d]
        rmcp = next(d for d in docs if d["kind"] == "RemoteMCPServer")
        self.assertEqual(
            rmcp["spec"]["headersFrom"],
            [{"name": "x-agent-name", "value": "hold-desk-agent"}],
        )

    def test_umbrella_local_values_default_unchanged(self):
        cwd = os.getcwd()
        os.chdir(ROOT)
        try:
            vals = bu.values("local", grants=False)
        finally:
            os.chdir(cwd)
        mcp = vals["hold-desk-mcp"]
        self.assertNotIn("env", mcp)
        self.assertNotIn("grantsPolicy", mcp)
        self.assertNotIn("extraVolumes", mcp)
        self.assertNotIn("extraVolumeMounts", mcp)

    def test_umbrella_grants_opt_in_refuses_0_1_1(self):
        cwd = os.getcwd()
        os.chdir(ROOT)
        try:
            with self.assertRaises(SystemExit) as ctx:
                bu.values("local", grants=True)
        finally:
            os.chdir(cwd)
        msg = str(ctx.exception)
        self.assertIn("0.1.1", msg)
        self.assertIn("grants-configmap.yaml", msg)

    def test_umbrella_grants_opt_in_merges_overlay_for_0_1_2(self):
        import copy
        cwd = os.getcwd()
        os.chdir(ROOT)
        try:
            rs_012 = copy.deepcopy(bu.RS)
            rs_012["tiers"]["local"]["hold-desk-mcp"]["version"] = "0.1.2"
            vals = bu.values("local", grants=True, rs=rs_012)
        finally:
            os.chdir(cwd)
        mcp = vals["hold-desk-mcp"]
        env = {e["name"]: e["value"] for e in mcp["env"]}
        self.assertEqual(env["GRANTS_FILE"], "/grants/grants.json")
        self.assertIn("grantsPolicy", mcp)

    def _rendered_docs(self, include_cm=True, sub_path=None):
        mount = {"name": "grants", "mountPath": "/grants", "readOnly": True}
        if sub_path:
            mount["subPath"] = sub_path
        docs = [
            {
                "apiVersion": "apps/v1",
                "kind": "Deployment",
                "metadata": {"name": "hold-desk-mcp"},
                "spec": {
                    "template": {
                        "spec": {
                            "volumes": [{"name": "grants", "configMap": {"name": "hold-desk-mcp-grants"}}],
                            "containers": [
                                {
                                    "name": "hold-desk-mcp",
                                    "env": [{"name": "GRANTS_FILE", "value": "/grants/grants.json"}],
                                    "volumeMounts": [mount],
                                }
                            ],
                        }
                    }
                },
            }
        ]
        if include_cm:
            docs.append(
                {
                    "apiVersion": "v1",
                    "kind": "ConfigMap",
                    "metadata": {"name": "hold-desk-mcp-grants"},
                    "data": {"grants.json": json.dumps({"stages": {}, "skills": {}, "agents": {}})},
                }
            )
        return yaml.safe_dump_all(docs)

    def test_check_rendered_accepts_valid_manifests(self):
        with tempfile.TemporaryDirectory() as d:
            p = os.path.join(d, "rendered.yaml")
            with open(p, "w", encoding="utf-8") as fh:
                fh.write(self._rendered_docs(include_cm=True))
            self.assertEqual(smg.main(["--check-rendered", p]), 0)

    def test_check_rendered_refuses_missing_configmap_0_1_1(self):
        import io
        from contextlib import redirect_stdout
        with tempfile.TemporaryDirectory() as d:
            p = os.path.join(d, "rendered.yaml")
            with open(p, "w", encoding="utf-8") as fh:
                fh.write(self._rendered_docs(include_cm=False))
            buf = io.StringIO()
            with redirect_stdout(buf):
                rc = smg.main(["--check-rendered", p, "--version", "0.1.1"])
            self.assertEqual(rc, 1)
            out = buf.getvalue()
            self.assertIn("ConfigMap/hold-desk-mcp-grants", out)
            self.assertIn("0.1.1", out)

    def test_check_rendered_refuses_subpath_mount(self):
        with tempfile.TemporaryDirectory() as d:
            p = os.path.join(d, "rendered.yaml")
            with open(p, "w", encoding="utf-8") as fh:
                fh.write(self._rendered_docs(include_cm=True, sub_path="grants.json"))
            self.assertEqual(smg.main(["--check-rendered", p]), 1)


if __name__ == "__main__":
    unittest.main()
