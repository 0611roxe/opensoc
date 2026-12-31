import os
import sys
import unittest

import socgen.lib.planning.topology_planner as topology_planner
from socgen.lib.support import absolute_path, lookup, read_yaml_file, stringify
from socgen.tests.helpers import remove_tree, run_command


class TestTopologyPlanner(unittest.TestCase):
    def test_contract(self):
        ROOT = absolute_path("../../../..", os.path.dirname(__file__))
        OUT = os.path.join(ROOT, "build", "socgen_test", "topology_planner")
        GENERATOR = os.path.join(ROOT, "tools", "socgen", "socgen.py")
        remove_tree(OUT)
        out = OUT
        config = os.path.join(ROOT, "soc/configs/topology.yaml")
        (output, status) = run_command(sys.executable, GENERATOR, "--config", config, "--out", out)
        if status != 0:
            self.fail(f"topology generation failed:\n{stringify(output)}")
        normalized = read_yaml_file(os.path.join(out, "normalized.yaml"))
        plan = topology_planner.plan(
            normalized=normalized, adapter_catalog=None, runtime_iterations=1, typed_runtime=False
        )
        if [entry["ingress_adapters"] for entry in plan["masters"]] != [["direct"]]:
            self.fail("master planner changed direct ingress")
        targets = {entry["id"]: entry["target_adapters"] for entry in plan["targets"]}
        if "axi_width_downsizer_64_to_32" not in targets["port_a"]:
            self.fail("missing width conversion")
        if not (
            "axi_to_axi_lite" in targets["port_b"]
            and lookup(targets["port_b"], -1).startswith("axi_lite_to_apb4")
        ):
            self.fail("missing APB conversion")
        print("SOCGEN_TOPOLOGY_PLANNER_PASS masters=1 targets=2")
