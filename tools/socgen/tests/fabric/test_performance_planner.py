import copy
import unittest

import socgen.lib.planning.performance_planner as performance_planner
from socgen.lib.support import dig, items, lookup


class TestPerformancePlanner(unittest.TestCase):
    def test_contract(self):
        base = {
            "fabric": {
                "performance": {
                    "ingress_cdc_log_depth": 3,
                    "ingress_cdc_sync_stages": 3,
                    "max_master_transactions": 16,
                }
            },
            "masters": [
                {
                    "name": "cpu",
                    "protocol": "axi4",
                    "performance": {"max_read_outstanding": 8},
                    "qos": {"priority": 0},
                },
                {
                    "name": "dma",
                    "protocol": "ahb_lite",
                    "performance": {"posted_write_enable": True, "posted_write_depth": 4},
                    "qos": {"priority": 2},
                },
            ],
            "targets": {
                "mem": {
                    "protocol": "axi4",
                    "transaction": {"max_outstanding": 8},
                    "performance": {
                        "queue_depth": 4,
                        "b_response_slices": 1,
                        "post_limiter_register_slices": 2,
                    },
                    "qos": {"grant_quantum": 8, "aging_thresholds": [16, 32, 64]},
                },
                "regs": {"protocol": "apb4"},
            },
            "features": {
                "qos": {"enabled": True, "levels": 4, "aging_cycles": 128, "runtime_config": True}
            },
        }
        plan = performance_planner.plan(base)
        if dig(plan, "fabric", "ingress_cdc_log_depth") != 3:
            self.fail("fabric performance override lost")
        if dig(plan, "fabric", "ingress_cdc_sync_stages") != 3:
            self.fail("fabric CDC synchronizer override lost")
        if dig(plan, "masters", "dma", "posted_write_depth") != 4:
            self.fail("AHB posted depth lost")
        if dig(plan, "targets", "mem", "queue_depth") != 4:
            self.fail("target queue lost")
        if dig(plan, "targets", "mem", "b_response_slices") != 1:
            self.fail("target B-response slice lost")
        if dig(plan, "targets", "mem", "post_limiter_register_slices") != 2:
            self.fail("target post-limiter slices lost")
        if dig(plan, "qos", "masters", "dma", "priority") != 2:
            self.fail("QoS priority lost")
        if dig(plan, "qos", "targets", "mem") != {
            "enabled": True,
            "grant_quantum": 8,
            "aging_thresholds": [16, 32, 64],
            "max_promotions": 3,
        }:
            self.fail("QoS target policy lost")

        def build_negative_case(value):
            value.get("fabric").get("performance")["ingress_cdc_log_depth"] = 5
            return value.get("fabric").get("performance")["ingress_cdc_log_depth"]

        def build_negative_case_2(value):
            value.get("targets").get("mem").get("performance")["queue_depth"] = 3
            return value.get("targets").get("mem").get("performance")["queue_depth"]

        def build_negative_case_3(value):
            value.get("targets").get("mem").get("performance")["b_response_slices"] = 3
            return value.get("targets").get("mem").get("performance")["b_response_slices"]

        def build_negative_case_4(value):
            value.get("targets").get("mem").get("performance")["post_limiter_register_slices"] = 3
            return (
                value.get("targets").get("mem").get("performance")["post_limiter_register_slices"]
            )

        def build_negative_case_5(value):
            value.get("targets").get("regs")["performance"] = {"max_outstanding": 2}
            return value.get("targets").get("regs")["performance"]

        def build_negative_case_6(value):
            lookup(value.get("masters"), 0).get("performance")["posted_write_enable"] = True
            return lookup(value.get("masters"), 0).get("performance")["posted_write_enable"]

        def build_negative_case_7(value):
            lookup(value.get("masters"), 0).get("qos")["priority"] = 4
            return lookup(value.get("masters"), 0).get("qos")["priority"]

        def build_negative_case_8(value):
            lookup(value.get("masters"), 0).get("performance")["cdc_sync_stages"] = 1
            return lookup(value.get("masters"), 0).get("performance")["cdc_sync_stages"]

        def build_negative_case_9(value):
            value.get("targets").get("regs")["performance"] = {"cdc_sync_stages": 3}
            return value.get("targets").get("regs")["performance"]

        def build_negative_case_10(value):
            value.get("targets").get("mem").get("qos")["aging_thresholds"] = [1, 2]
            return value.get("targets").get("mem").get("qos")["aging_thresholds"]

        negative_cases = {
            "cdc_depth": build_negative_case,
            "queue_depth": build_negative_case_2,
            "b_response_slices": build_negative_case_3,
            "post_limiter_register_slices": build_negative_case_4,
            "apb_outstanding": build_negative_case_5,
            "posted_protocol": build_negative_case_6,
            "priority": build_negative_case_7,
            "sync_stages": build_negative_case_8,
            "apb_sync_stages": build_negative_case_9,
            "aging_thresholds": build_negative_case_10,
        }
        for label, mutation in items(negative_cases):
            invalid = copy.deepcopy(base)
            mutation(invalid)
            try:
                performance_planner.plan(invalid)
                self.fail(f"performance negative {label} unexpectedly passed")
            except performance_planner.Error:
                pass
        print(f"SOCGEN_PERFORMANCE_PLANNER_PASS static=1 qos=1 negatives={len(negative_cases)}")
