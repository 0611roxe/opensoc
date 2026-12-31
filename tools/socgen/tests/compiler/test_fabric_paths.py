"""Protect address ordering, path coverage and the relationship between paths and RTL."""

import os
import unittest
from pathlib import Path
from unittest.mock import patch

from socgen.lib.compiler import compiler, generator_application, input_resolution
from socgen.lib.compiler.address_map import resolve_regions
from socgen.lib.compiler.config_values import Fabric
from socgen.lib.compiler.endpoint_resolution import resolve_endpoints
from socgen.lib.compiler.fabric_paths import plan_paths
from socgen.lib.compiler.generation_metadata import ROOT, generator_components
from socgen.lib.diagnostics import Error
from socgen.lib.planning import capability_planner
from socgen.lib.support import read_yaml_file, yaml_text
from socgen.tests.helpers import temporary


class FabricPaths(unittest.TestCase):
    def setUp(self):
        self.config = read_yaml_file("soc/configs/topology.yaml")
        self.fabric = Fabric.parse(self.config["fabric"])

    def resolve(self, root=ROOT):
        ports = resolve_endpoints(self.config, self.fabric, "topology_only")
        addresses = resolve_regions(self.fabric.address_width, self.config, ports, root=root)
        return ports, addresses

    def paths(self):
        ports, addresses = self.resolve()
        return plan_paths(self.config, self.fabric, ports, addresses, None)

    def test_regions_keep_index_order_and_exclude_the_end_address(self):
        first, second = self.config["regions"]
        first["index"], second["index"] = 1, 0
        first["end"] = second["start"]
        _, addresses = self.resolve()
        self.assertEqual(list(addresses.regions), ["window_b", "window_a"])
        self.assertTrue(addresses.contains(first["start"]))
        self.assertTrue(addresses.contains(first["end"]))
        self.assertFalse(addresses.contains(second["end"]))
        self.assertEqual([p["region"] for p in self.paths().paths], ["window_a", "window_b"])
        first["end"] += 1
        with self.assertRaisesRegex(Error, "overlap"):
            self.resolve()

    def test_reference_map_matches_by_name(self):
        with temporary() as tmp:
            self.config["reference_map"] = "address.yaml"
            windows = self.config["regions"][::-1]
            file = Path(tmp) / "address.yaml"
            file.write_text(yaml_text({"version": 1, "windows": windows}))
            _, addresses = self.resolve(tmp)
            self.assertEqual(addresses.reference_map, "address.yaml")
            changed = [{**windows[0], "end": 0}, windows[1]]
            file.write_text(yaml_text({"version": 1, "windows": changed}))
            with self.assertRaisesRegex(Error, "range mismatch for window_b"):
                self.resolve(tmp)

    def test_explicit_paths_cover_every_permitted_pair_once(self):
        first, second = self.config["paths"]
        for paths, reason in [
            ([first], "do not cover"),
            ([first, second, first], "duplicate path"),
        ]:
            with self.subTest(reason=reason), self.assertRaisesRegex(Error, reason):
                self.config["paths"] = paths
                self.paths()

    def test_explicit_path_honors_forced_master_cdc(self):
        self.config["masters"][0]["cdc"] = True
        with self.assertRaisesRegex(Error, "host->window_a lacks required CDC"):
            self.paths()
        for bridge in self.config["bridges"].values():
            bridge["cdc"] = True
        self.assertTrue(all(p["cdc_required"] and p["cdc"] for p in self.paths().paths))

    def test_profile_and_adapter_decisions_are_shared_with_the_emitter(self):
        with temporary() as tmp:
            config = Path(tmp) / "latency.yaml"
            base = os.path.relpath("soc/configs/fabric.yaml", tmp)
            config.write_text(
                yaml_text({"base_config": base, "fabric": {"adapter_profile": "latency"}})
            )
            request = compiler.prepare(["--config", str(config)], root=ROOT)
            with patch.object(capability_planner, "plan", wraps=capability_planner.plan) as search:
                inputs = input_resolution.resolve(
                    request, root=ROOT, components=generator_components(request.generator_profile)
                )
                plan = generator_application._plan(inputs).fabric_plan
            self.assertEqual(search.call_count, len(plan["masters"]) + len(plan["targets"]))
            for port in plan["masters"] + plan["targets"]:
                self.assertEqual(port["planning_cost"]["profile"], "latency")
            for path in plan["paths"]:
                master = plan["masters"][path["master_index"]]
                target = plan["targets"][path["target_index"]]
                self.assertEqual(master["id"], path["master_id"])
                self.assertEqual(target["id"], path["target_id"])
                self.assertEqual(plan["regions"][path["region_index"]]["id"], path["region_id"])
                chain = (
                    master["ingress_adapters"]
                    + ["normalized_axi_fabric"]
                    + target["target_adapters"]
                )
                self.assertEqual(
                    path["adapter_chain"], [stage for stage in chain if stage != "direct"]
                )
