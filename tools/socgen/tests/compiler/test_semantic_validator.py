import copy
import os
import sys
import unittest
from pathlib import Path

import socgen.lib.compiler.semantic_validator as semantic_validator
from socgen.lib.support import absolute_path, items, lookup, read_yaml_text, stringify
from socgen.tests.helpers import make_directory, remove_tree, run_command


class TestSemanticValidator(unittest.TestCase):
    def test_contract(self):
        ROOT = absolute_path("../../../..", os.path.dirname(__file__))
        OUT = os.path.join(ROOT, "build", "socgen_test", "semantic_validator")
        GENERATOR = os.path.join(ROOT, "tools", "socgen", "socgen.py")
        remove_tree(OUT)
        make_directory(OUT)
        config_path = os.path.join(ROOT, "soc", "configs", "topology.yaml")
        (output, status) = run_command(
            sys.executable, GENERATOR, "--config", config_path, "--out", OUT
        )
        if status != 0:
            self.fail(f"fixture generation failed:\n{stringify(output)}")
        valid = read_yaml_text(Path(os.path.join(OUT, "normalized.yaml")).read_text())
        if not semantic_validator.validate(valid):
            self.fail("valid semantic fixture failed")

        def build_negative_case(value):
            lookup(value.get("masters"), 0)["clock_domain"] = "missing"
            return lookup(value.get("masters"), 0)["clock_domain"]

        def build_negative_case_2(value):
            lookup(value.get("regions"), 0)["target"] = "missing"
            return lookup(value.get("regions"), 0)["target"]

        def build_negative_case_3(value):
            lookup(value.get("regions"), 0)["access"] = ["missing"]
            return lookup(value.get("regions"), 0)["access"]

        def build_negative_case_4(value):
            lookup(value.get("paths"), 0)["target"] = "missing"
            return lookup(value.get("paths"), 0)["target"]

        def build_negative_case_5(value):
            lookup(value.get("regions"), 1)["start"] = lookup(value.get("regions"), 0).get("start")
            return lookup(value.get("regions"), 1)["start"]

        negative_cases = {
            "master_clock": build_negative_case,
            "region_target": build_negative_case_2,
            "region_access": build_negative_case_3,
            "path_target": build_negative_case_4,
            "overlap": build_negative_case_5,
        }
        for label, mutation in items(negative_cases):
            invalid = copy.deepcopy(valid)
            mutation(invalid)
            try:
                semantic_validator.validate(invalid)
                self.fail(f"semantic negative {label} unexpectedly passed")
            except semantic_validator.Error:
                pass
        print(f"SOCGEN_SEMANTIC_VALIDATOR_PASS positive=1 negatives={len(negative_cases)}")
