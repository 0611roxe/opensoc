import unittest

import socgen.lib.diagnostics as diagnostics
import socgen.lib.planning.fabric_budget as fabric_budget
from socgen.lib.support import (
    dig,
    enumerate_values,
    flat_map_values,
    is_frozen,
    items,
    lookup,
    stringify,
)


class TestFabricBudget(unittest.TestCase):
    def test_contract(self):

        def endpoint(protocol, index, id_width):
            return {
                "index": index,
                "protocol": protocol,
                "data_width": 32,
                "id_width": id_width,
                "clock_domain": "fabric" if protocol == "axi4" else "peripheral",
            }

        def budget_ir(*, master_count, requested, cdc_depth):
            source_bits = max([master_count - 1, 0]).bit_length()
            target_id = 5 + source_bits
            masters = [
                {
                    "name": f"m{index}",
                    "index": index,
                    "endpoint": endpoint("axi4", index, 5),
                    "adapter_chain": ["direct"],
                    "plan": {"capabilities": {"max_outstanding": 16}},
                    "performance": {
                        "max_read_outstanding": requested,
                        "max_write_outstanding": requested,
                    },
                }
                for index in range(master_count)
            ]
            specs = [
                ["apb3", "apb3", ["axi_burst_splitter", "axi_to_axi_lite", "axi_lite_to_apb3_cdc"]],
                ["apb4", "apb4", ["axi_burst_splitter", "axi_to_axi_lite", "axi_lite_to_apb4_cdc"]],
                ["ahb", "ahb_lite", ["axi_burst_limiter", "axi_to_ahb_lite"]],
                ["axi_cdc", "axi4", ["axi_target_cdc"]],
                ["axi_width", "axi4", ["axi_width_downsizer_64_to_32"]],
            ]
            targets = [
                {
                    "name": name,
                    "index": index,
                    "endpoint": endpoint(protocol, index, target_id),
                    "adapter_chain": adapters,
                    "plan": {"capabilities": {"max_outstanding": 16}},
                    "performance": {
                        "max_outstanding": 16,
                        "cdc_log_depth": cdc_depth.bit_length() - 1,
                        "cdc_sync_stages": 2,
                        "register_slices": 0,
                        "post_limiter_register_slices": 0,
                        "b_response_slices": 0,
                        "latency_budget_cycles": 64,
                    },
                }
                for ((name, protocol, adapters), index) in enumerate_values(specs)
            ]

            def build_path(master):
                return [{"master": master["name"], "target": target["name"]} for target in targets]

            paths = flat_map_values(build_path(master) for master in masters)
            return {
                "config": f"budget_{stringify(master_count)}_{stringify(requested)}_{stringify(cdc_depth)}",
                "fabric": {"local_id_width": 5, "target_id_width": target_id},
                "masters": masters,
                "targets": targets,
                "paths": paths,
            }

        matrix = 0
        for masters in [1, 2, 3]:
            for outstanding in [1, 2, 4, 8, 16]:
                for depth in [1, 2, 4, 8]:
                    report = fabric_budget.build(
                        budget_ir(master_count=masters, requested=outstanding, cdc_depth=depth)
                    )
                    matrix = matrix + 1
                    if not (is_frozen(report) and is_frozen(report.get("targets"))):
                        self.fail("budget report is not deeply frozen")
                    if dig(report, "id", "source_bits") != max([masters - 1, 0]).bit_length():
                        self.fail("ID source-bit accounting mismatch")
                    by_name = {entry["name"]: entry for entry in report["targets"]}
                    if not all(
                        dig(by_name, name, "bridge", "serialization") == "single_outstanding"
                        for name in ["apb3", "apb4", "ahb"]
                    ):
                        self.fail("APB3/APB4/AHB serialization was not modeled")
                    if not (
                        dig(by_name, "apb3", "bridge", "max_burst_expansion") == 256
                        and dig(by_name, "apb4", "bridge", "max_burst_expansion") == 256
                    ):
                        self.fail("burst expansion was not modeled")
                    if not (
                        dig(by_name, "axi_cdc", "cdc", "command_fifo_depth") == depth
                        and dig(by_name, "axi_cdc", "cdc", "estimated_penalty_cycles") == 5
                    ):
                        self.fail("CDC depth/penalty mismatch")
                    if (
                        dig(by_name, "axi_width", "bridge", "width_conversion")
                        != "axi_width_downsizer_64_to_32"
                    ):
                        self.fail("32/64 width conversion was not reported")
                    expected_cdc_warning = outstanding > depth
                    actual_cdc_warning = any(
                        warning.get("path") == "target:axi_cdc" for warning in report["warnings"]
                    )
                    if actual_cdc_warning != expected_cdc_warning:
                        self.fail("CDC outstanding warning boundary mismatch")
                    markdown = fabric_budget.render_markdown(report)
                    if "| axi_cdc |" not in markdown:
                        self.fail("budget Markdown omitted target data")
        bad = budget_ir(master_count=3, requested=1, cdc_depth=4)
        bad.get("fabric")["target_id_width"] = 5

        def mutate_ir(ir):
            lookup(ir.get("masters"), 0).get("plan").get("capabilities")["max_outstanding"] = 2
            lookup(ir.get("masters"), 0).get("plan").get("capabilities")[
                "enforce_requested_outstanding"
            ] = True
            return (
                lookup(ir.get("masters"), 0)
                .get("plan")
                .get("capabilities")["enforce_requested_outstanding"]
            )

        bad_2 = budget_ir(master_count=1, requested=4, cdc_depth=4)
        mutate_ir(bad_2)

        def mutate_ir_2(ir):
            target = next(
                (entry for entry in ir.get("targets") if entry.get("name") == "axi_cdc"), None
            )
            target.get("plan").get("capabilities")["max_outstanding"] = 8
            target.get("plan").get("capabilities")["enforce_configured_outstanding"] = True
            target.get("performance")["max_outstanding"] = 16
            return target.get("performance")["max_outstanding"]

        bad_3 = budget_ir(master_count=1, requested=1, cdc_depth=4)
        mutate_ir_2(bad_3)

        def mutate_ir_3(ir):
            target = next(
                (entry for entry in ir.get("targets") if entry.get("name") == "axi_cdc"), None
            )
            target.get("plan").get("capabilities")["min_cdc_fifo_depth"] = 4
            return target.get("plan").get("capabilities")["min_cdc_fifo_depth"]

        bad_4 = budget_ir(master_count=1, requested=1, cdc_depth=2)
        mutate_ir_3(bad_4)

        def mutate_ir_4(ir):
            target = next(
                (entry for entry in ir.get("targets") if entry.get("name") == "apb4"), None
            )
            target.get("plan").get("capabilities")["requires_parallel_outstanding"] = True
            return target.get("plan").get("capabilities")["requires_parallel_outstanding"]

        bad_5 = budget_ir(master_count=1, requested=1, cdc_depth=4)
        mutate_ir_4(bad_5)
        negatives = {
            "undersized target ID": bad,
            "master capability": bad_2,
            "target capability": bad_3,
            "CDC provider minimum": bad_4,
            "serial bridge parallel requirement": bad_5,
        }
        for label, invalid in items(negatives):
            try:
                fabric_budget.build(invalid)
                self.fail(f"{label} unexpectedly passed")
            except diagnostics.Error as error:
                if error.code != "SOCGEN-E431":
                    self.fail(f"{label} diagnostic mismatch: {stringify(error.formatted())}")
        print(
            f"SOCGEN_FABRIC_BUDGET_PASS matrix={stringify(matrix)} masters=1,2,3 outstanding=1,2,4,8,16 cdc=1,2,4,8 protocols=APB3,APB4,AHB,AXI width=32/64 negatives={len(negatives)}"
        )
