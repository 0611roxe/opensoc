import argparse
import io
import unittest
from contextlib import redirect_stdout
from unittest.mock import patch

from socgen.lib.cli import project, project_reports
from socgen.lib.diagnostics import Error


class TestProjectCLI(unittest.TestCase):
    def test_catalog_limits(self):
        entry = {
            "kind": "memory",
            "instances": {"min": 1, "max": 3},
            "interface": {"protocols": ["axi4"]},
            "address": {"default_size": 4096, "aliases": False},
            "interrupts": {"role": "none"},
        }
        with redirect_stdout(io.StringIO()) as output:
            project_reports.list_ip({"ram": entry})
        self.assertIn("ram\tmemory\t1..3\taxi4\t0x1000\tno\tnone", output.getvalue())

    def test_reject_invalid_path_before_lookup(self):
        for query in ("", ":t", "m:", "m:t:", "m:t:extra"):
            with self.subTest(path=query), self.assertRaisesRegex(Error, "MASTER:TARGET"):
                project_reports.inspect_path({}, query)

    def test_edges_use_region_access_and_sorted_irqs(self):
        ir = {
            "masters": [
                {"name": "cpu", "endpoint": {"protocol": "axi4", "clock_domain": "fabric"}}
            ],
            "targets": [{"name": "apb", "endpoint": {"clock_domain": "slow"}}],
            "regions": [
                {"target": "apb", "name": name, "access": ["cpu"]} for name in ["uart", "alias"]
            ],
            "paths": [{"master": "cpu", "target": "apb", "cdc": True}],
            "interrupts": [{"owner": "uart", "source": v} for v in (12, 2)],
            "source_contract": {
                "project_resolution": {
                    "instances": [{"name": "uart", "target": "apb"}],
                    "simulation_contract": {"master_expectations": {"cpu": {"required": True}}},
                }
            },
        }
        edges = project_reports.graph_edges(ir)
        self.assertEqual([edge.region for edge in edges], ["alias", "uart"])
        self.assertEqual(edges[0].irq_sources, "2,12")
        self.assertIn("cdc=yes initiator=axi4 required irq=2,12", edges[1].dot())

    def test_alias_inherits_default_access_and_removes_cleanly(self):
        instances = {"dev": {"type": "example"}}
        args = argparse.Namespace(
            cmd="add-alias", name="mirror", peripheral="dev", access=None, address="fixed:0"
        )
        entry = {"address": {"aliases": True, "discrete_windows": True}}
        with patch.object(project, "installed_catalog", return_value={"example": entry}):
            project.edit_alias(instances, args)
            self.assertEqual(instances["dev"]["aliases"][0]["access"], ["core"])
            with self.assertRaisesRegex(Error, "already exists"):
                project.edit_alias(instances, args)
        args.cmd = "remove-alias"
        project.edit_alias(instances, args)
        self.assertEqual(instances, {"dev": {"type": "example"}})

    def test_edit_values_preserve_zero_and_false(self):
        doc = {"peripherals": {"dev": {}}}
        project.set_value(doc, "peripherals.dev.address=0")
        project.set_value(doc, "peripherals.dev.enabled=false")
        self.assertIs(doc["peripherals"]["dev"]["enabled"], False)
        self.assertEqual(doc["peripherals"]["dev"]["address"], 0)
        with self.assertRaisesRegex(Error, "unknown configuration object"):
            project.set_value(doc, "peripherals.absent.address=0")
