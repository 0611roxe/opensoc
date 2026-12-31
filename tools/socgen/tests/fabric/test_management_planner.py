import copy
import unittest

import socgen.lib.planning.management_planner as management_planner
from socgen.lib.support import has_value, items


class TestManagementPlanner(unittest.TestCase):
    def test_contract(self):
        base = {
            "features": {
                "runtime_config": {
                    "enabled": True,
                    "base_address": 268435456,
                    "authorized_masters": ["core"],
                    "boot_regions": ["ram"],
                    "timeout_cycles": 4096,
                }
            },
            "fabric": {"clock_domain": "axi"},
            "configuration_abi": {"address_width": 13},
            "masters": [
                {"name": "core", "protocol": "axi4"},
                {"name": "dma", "protocol": "ahb_lite"},
            ],
            "regions": [{"name": "ram", "start": 16777216, "end": 33554432, "access": ["core"]}],
        }
        plan = management_planner.plan(base)
        if not (plan.get("base_address") == 268435456 and plan.get("size_bytes") == 8192):
            self.fail("management window mismatch")
        if not (
            plan.get("authorized_master_mask") == 1 and plan.get("routing") == "ingress_pre_fabric"
        ):
            self.fail("management authorization mismatch")
        if not (
            plan.get("boot_regions") == ["ram"]
            and plan.get("boot_region_mask") == 1
            and (plan.get("reset_fabric_enable") is True)
        ):
            self.fail("management boot policy mismatch")
        disabled = copy.deepcopy(base)
        disabled.get("features").get("runtime_config")["enabled"] = False
        if has_value(management_planner.plan(disabled).get("enabled")):
            self.fail("disabled management contract mismatch")

        def build_negative_case(value):
            value.get("features").get("runtime_config")["base_address"] += 4
            return value.get("features").get("runtime_config")["base_address"]

        def build_negative_case_2(value):
            value.get("features").get("runtime_config")["base_address"] = 16777216
            return value.get("features").get("runtime_config")["base_address"]

        def build_negative_case_3(value):
            value.get("features").get("runtime_config")["authorized_masters"] = ["ghost"]
            return value.get("features").get("runtime_config")["authorized_masters"]

        def build_negative_case_4(value):
            value.get("features").get("runtime_config")["authorized_masters"] = ["dma"]
            return value.get("features").get("runtime_config")["authorized_masters"]

        def build_negative_case_5(value):
            value.get("features").get("runtime_config")["authorized_masters"] = ["core", "core"]
            return value.get("features").get("runtime_config")["authorized_masters"]

        def build_negative_case_6(value):
            value.get("masters").append({"name": "debug", "protocol": "axi4"})
            value.get("features").get("runtime_config")["authorized_masters"] = ["core", "debug"]
            return value.get("features").get("runtime_config")["authorized_masters"]

        def build_negative_case_7(value):
            value.get("features").get("runtime_config")["timeout_cycles"] = 0
            return value.get("features").get("runtime_config")["timeout_cycles"]

        def build_negative_case_8(value):
            value.get("features").get("runtime_config")["boot_regions"] = ["ghost"]
            return value.get("features").get("runtime_config")["boot_regions"]

        def build_negative_case_9(value):
            value.get("regions").append(
                {"name": "dma_ram", "start": 33554432, "end": 34603008, "access": ["dma"]}
            )
            value.get("features").get("runtime_config")["boot_regions"] = ["dma_ram"]
            return value.get("features").get("runtime_config")["boot_regions"]

        negative_cases = {
            "unaligned": build_negative_case,
            "overlap": build_negative_case_2,
            "unknown_master": build_negative_case_3,
            "ahb_master": build_negative_case_4,
            "duplicate_master": build_negative_case_5,
            "multiple_master": build_negative_case_6,
            "timeout": build_negative_case_7,
            "unknown_boot_region": build_negative_case_8,
            "unauthorized_boot_region": build_negative_case_9,
        }
        for label, mutation in items(negative_cases):
            invalid = copy.deepcopy(base)
            mutation(invalid)
            try:
                management_planner.plan(invalid)
                self.fail(f"management negative {label} unexpectedly passed")
            except management_planner.Error:
                pass
        print(
            f"SOCGEN_MANAGEMENT_PLANNER_PASS enabled=1 disabled=1 negatives={len(negative_cases)}"
        )
