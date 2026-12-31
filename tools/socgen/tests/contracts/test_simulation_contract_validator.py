import copy
import os
import unittest
from pathlib import Path

import socgen.lib.contracts.simulation_contract_validator as simulation_contract_validator
from socgen.lib.support import (
    delete,
    dig,
    is_frozen,
    items,
    lookup,
    read_yaml_text,
    stringify,
    yaml_text,
)
from socgen.tests.helpers import make_directory, temporary


class TestSimulationContractValidator(unittest.TestCase):
    def test_contract(self):

        def deep_copy(value):
            return copy.deepcopy(value)

        def expect_error(contract, ir, label, fragment=None, *, output_root=None):
            try:
                simulation_contract_validator.validate(contract, ir=ir, output_root=output_root)
                return self.fail(f"{label} unexpectedly passed")
            except simulation_contract_validator.Error as error:
                if error.code != "SOCGEN-E610":
                    self.fail(f"{label} returned wrong code {stringify(error.code)}")
                if fragment and fragment not in stringify(error):
                    return self.fail(f"{label} returned unhelpful diagnostic {error}")

        contract = {
            "schema": 2,
            "config": "unit_soc",
            "project_schema": 2,
            "design": {
                "top_module": "socgen_unit_soc_design_top",
                "simulation_top_module": "socgen_unit_soc_sim_top",
                "simulation_file": "generated/unit_soc_tb_bindings.sv",
                "filelists": {"design": "design.f", "verilator": "verilator.f", "xsim": "vivado.f"},
            },
            "firmware": {
                "build_contract": "generated/build_contract.yaml",
                "memory_define": "SOCGEN_PROJECT_FIRMWARE_MEM",
                "boot_target": "boot_memory",
                "image_base": 16777216,
            },
            "clocks": [
                {"domain": "fabric", "port": "fabric_clk_i", "period_ns": 10, "phase_ns": 0},
                {"domain": "apb", "port": "apb_clk_i", "period_ns": 14, "phase_ns": 3},
            ],
            "resets": [
                {
                    "domain": "fabric",
                    "port": "fabric_rst_ni",
                    "active": "low",
                    "release_after_reference_cycles": 12,
                },
                {
                    "domain": "apb",
                    "port": "apb_rst_ni",
                    "active": "low",
                    "release_after_reference_cycles": 12,
                },
            ],
            "external_ports": [
                {
                    "name": "boot_addr_i",
                    "owners": ["core"],
                    "direction": "input",
                    "width": 32,
                    "required": True,
                    "default_policy": "reset_vector",
                },
                {"name": "uart0_tx_o", "owners": ["uart0"], "direction": "output", "width": 1},
            ],
            "memories": [
                {
                    "target": "boot_memory",
                    "role": "boot",
                    "size": 262144,
                    "clock_domain": "fabric",
                    "protocol": "axi4",
                    "address_width": 32,
                    "data_width": 32,
                    "id_width": 5,
                    "init": "firmware",
                    "provider_variant": "behavioral",
                },
                {
                    "target": "dsram",
                    "role": "data",
                    "size": 16384,
                    "clock_domain": "fabric",
                    "protocol": "axi4",
                    "address_width": 32,
                    "data_width": 32,
                    "id_width": 5,
                    "init": "zero",
                    "provider_variant": "behavioral",
                },
            ],
            "master_expectations": [
                {
                    "name": "core",
                    "index": 0,
                    "required": True,
                    "min_accepted": 1,
                    "min_completed": 1,
                    "max_response_errors": 0,
                    "max_decerr": 0,
                }
            ],
            "observers": {
                "console": {"instance": "uart0", "tx_port": "uart0_tx_o"},
                "interrupts": {
                    role: {
                        "signal": f"{stringify(role)}_irq_o",
                        "endpoint": f"irq.{stringify(role)}",
                        "signal_kind": "level",
                        "sources": [1] if role == "external" else [],
                    }
                    for role in ["external", "software", "timer"]
                },
                "mailbox": {
                    "memory": "dsram",
                    "target": "dsram",
                    "offset": 16368,
                    "stage_offset": 16364,
                    "expected_offset": 16360,
                    "got_offset": 16356,
                    "pass_value": 1515897054,
                    "fail_value": 3735929054,
                },
                "drain_targets": ["boot_memory", "dsram"],
            },
            "run": {
                "mode": "firmware_boot",
                "error_response": "precise_load_access_fault",
                "default_simulator": "verilator",
                "seed": 1,
                "timeout_cycles": 200000,
                "reference_clock_domain": "fabric",
                "require_special_activity": True,
            },
            "result": {
                "pass_marker": "SOCGEN_PROJECT_BOOT_PASS",
                "fail_marker": "SOCGEN_PROJECT_BOOT_FAIL",
                "pass_value": 1515897054,
                "fail_value": 3735929054,
            },
        }

        def build_endpoint(name):
            return {
                "name": name,
                "endpoint": {
                    "protocol": "axi4",
                    "address_width": 32,
                    "data_width": 32,
                    "id_width": 5,
                    "clock_domain": "fabric",
                },
            }

        endpoint = build_endpoint
        ir = {
            "config": "unit_soc",
            "fabric": {"address_width": 32},
            "masters": [{"name": "core", "index": 0}],
            "targets": [endpoint("boot_memory"), endpoint("dsram")],
            "regions": [
                {"name": "isram", "target": "boot_memory", "start": 16777216, "end": 17039360},
                {"name": "dsram", "target": "dsram", "start": 25165824, "end": 25182208},
            ],
        }
        validated = simulation_contract_validator.validate(contract, ir=ir)
        if not (
            is_frozen(validated)
            and is_frozen(validated.get("design"))
            and is_frozen(validated.get("clocks"))
            and is_frozen(lookup(validated.get("clocks"), 0))
        ):
            self.fail("validated contract is not deeply frozen")
        if validated != contract:
            self.fail("validator changed its input")
        if simulation_contract_validator.validate(contract, ir=ir) != validated:
            self.fail("validator is not deterministic")
        pin_contract = deep_copy(contract)
        pin_contract.get("external_ports").extend(
            [
                {"name": "device_out", "direction": "output", "width": 32},
                {"name": "device_oe", "direction": "output", "width": 32},
                {"name": "device_in", "direction": "input", "width": 32},
            ]
        )
        pin_contract["pin_connections"] = [
            {"from": "device_out", "to": "device_in", "enable": "device_oe"}
        ]
        simulation_contract_validator.validate(pin_contract, ir=ir)
        scalar_enable = deep_copy(pin_contract)
        lookup(scalar_enable.get("pin_connections"), 0)["enable"] = "uart0_tx_o"
        simulation_contract_validator.validate(scalar_enable, ir=ir)
        unconditional = deep_copy(pin_contract)
        delete(lookup(unconditional.get("pin_connections"), 0), "enable")
        simulation_contract_validator.validate(unconditional, ir=ir)

        def mutate_c(c):
            lookup(c.get("pin_connections"), 0)["from"] = "missing"
            return lookup(c.get("pin_connections"), 0)["from"]

        def mutate_c_2(c):
            lookup(c.get("pin_connections"), 0)["to"] = "device_out"
            return lookup(c.get("pin_connections"), 0)["to"]

        def mutate_c_3(c):
            lookup(c.get("pin_connections"), 0)["from"] = "uart0_tx_o"
            return lookup(c.get("pin_connections"), 0)["from"]

        def mutate_c_4(c):
            lookup(c.get("external_ports"), -1)["width"] = 8
            lookup(c.get("external_ports"), -3)["width"] = 8
            return lookup(c.get("external_ports"), -3)["width"]

        def mutate_c_5(c):
            lookup(c.get("pin_connections"), 0)["from"] = "device_out; $finish;"
            return lookup(c.get("pin_connections"), 0)["from"]

        def mutate_c_6(c):
            c["pin_connections"] *= 2
            return c["pin_connections"]

        def mutate_c_7(c):
            lookup(c.get("pin_connections"), 0)["invert"] = True
            return lookup(c.get("pin_connections"), 0)["invert"]

        for label, mutation in items(
            {
                "unknown pin": mutate_c,
                "wrong pin direction": mutate_c_2,
                "pin width mismatch": mutate_c_3,
                "enable width mismatch": mutate_c_4,
                "expression injection": mutate_c_5,
                "duplicate pin driver": mutate_c_6,
                "unknown connection field": mutate_c_7,
            }
        ):
            bad = deep_copy(pin_contract)
            mutation(bad)
            expect_error(bad, ir, label)
        pin_ir = deep_copy(ir)
        pin_ir["source_contract"] = {
            "project_resolution": {"simulation_contract": {"pin_connections": []}}
        }
        expect_error(pin_contract, pin_ir, "pin wiring differs from IR", "differ from resolved IR")
        negatives = []

        def build_mutate(label, fragment, callback):
            candidate = deep_copy(contract)
            callback(candidate)
            expect_error(candidate, ir, label, fragment)
            return negatives.append(label)

        mutate = build_mutate

        def check_unknown_top_field(c):
            c["unexpected"] = True
            return c["unexpected"]

        mutate("unknown top field", "unknown field", callback=check_unknown_top_field)

        def check_missing_schema(c):
            return delete(c, "schema")

        mutate("missing schema", "missing schema", callback=check_missing_schema)

        def check_phase_outside_period(c):
            lookup(c.get("clocks"), 0)["phase_ns"] = 10
            return lookup(c.get("clocks"), 0)["phase_ns"]

        mutate("phase outside period", "phase_ns", callback=check_phase_outside_period)

        def check_duplicate_clock_domain(c):
            lookup(c.get("clocks"), 1)["domain"] = "fabric"
            return lookup(c.get("clocks"), 1)["domain"]

        mutate("duplicate clock domain", "duplicates", callback=check_duplicate_clock_domain)

        def check_reset_domain_mismatch(c):
            lookup(c.get("resets"), 1)["domain"] = "other"
            return lookup(c.get("resets"), 1)["domain"]

        mutate("reset domain mismatch", "domain sets differ", callback=check_reset_domain_mismatch)

        def check_required_input_policy(c):
            return delete(lookup(c.get("external_ports"), 0), "default_policy")

        mutate("required input policy", "default_policy", callback=check_required_input_policy)

        def check_duplicate_external_port(c):
            return c.get("external_ports").append(deep_copy(lookup(c.get("external_ports"), 0)))

        mutate("duplicate external port", "duplicates", callback=check_duplicate_external_port)

        def check_zero_id_width(c):
            lookup(c.get("memories"), 0)["id_width"] = 0
            return lookup(c.get("memories"), 0)["id_width"]

        mutate("zero id width", "id_width", callback=check_zero_id_width)

        def check_unknown_memory_variant(c):
            lookup(c.get("memories"), 0)["provider_variant"] = "silent_fallback"
            return lookup(c.get("memories"), 0)["provider_variant"]

        mutate("unknown memory variant", "provider_variant", callback=check_unknown_memory_variant)

        def check_second_boot_memory(c):
            lookup(c.get("memories"), 1)["role"] = "boot"
            lookup(c.get("memories"), 1)["init"] = "firmware"
            return lookup(c.get("memories"), 1)["init"]

        mutate("second boot memory", "exactly one", callback=check_second_boot_memory)

        def check_console_is_input(c):
            lookup(c.get("external_ports"), 1)["direction"] = "input"
            return lookup(c.get("external_ports"), 1)["direction"]

        mutate("console is input", "declared output", callback=check_console_is_input)

        def check_mailbox_overflow(c):
            c.get("observers").get("mailbox")["offset"] = 16384
            return c.get("observers").get("mailbox")["offset"]

        mutate("mailbox overflow", "outside dsram", callback=check_mailbox_overflow)

        def check_missing_timer_observer(c):
            return delete(c.get("observers").get("interrupts"), "timer")

        mutate("missing timer observer", "missing timer", callback=check_missing_timer_observer)

        def check_same_result_marker(c):
            c.get("result")["fail_marker"] = c.get("result").get("pass_marker")
            return c.get("result")["fail_marker"]

        mutate("same result markers", "markers must differ", callback=check_same_result_marker)

        def check_invalid_run_mode(c):
            c.get("run")["mode"] = "cpu_guess"
            return c.get("run")["mode"]

        mutate("invalid run mode", "run.mode", callback=check_invalid_run_mode)

        def check_invalid_error_capability(c):
            c.get("run")["error_response"] = "ignore"
            return c.get("run")["error_response"]

        mutate(
            "invalid error capability",
            "run.error_response",
            callback=check_invalid_error_capability,
        )

        def check_external_mode_with_cpu_trap_capability(c):
            c.get("run")["mode"] = "external_axi"
            return c.get("run")["mode"]

        mutate(
            "external mode with CPU trap capability",
            "requires recoverable_bus_error",
            callback=check_external_mode_with_cpu_trap_capability,
        )

        def check_invalid_special_activity_policy(c):
            c.get("run")["require_special_activity"] = "optional"
            return c.get("run")["require_special_activity"]

        mutate(
            "invalid special activity policy",
            "require_special_activity",
            callback=check_invalid_special_activity_policy,
        )

        def check_unsafe_path(c):
            c.get("design").get("filelists")["design"] = "../design.f"
            return c.get("design").get("filelists")["design"]

        mutate("unsafe path", "escapes", callback=check_unsafe_path)

        def check_master_minimum_inversion(c):
            lookup(c.get("master_expectations"), 0)["min_completed"] = 2
            return lookup(c.get("master_expectations"), 0)["min_completed"]

        mutate("master minimum inversion", "cannot exceed", callback=check_master_minimum_inversion)

        def check_master_required_zero(c):
            lookup(c.get("master_expectations"), 0)["min_accepted"] = 0
            lookup(c.get("master_expectations"), 0)["min_completed"] = 0
            return lookup(c.get("master_expectations"), 0)["min_completed"]

        mutate("master required zero", "at least one", callback=check_master_required_zero)

        def check_master_index_gap(c):
            lookup(c.get("master_expectations"), 0)["index"] = 1
            return lookup(c.get("master_expectations"), 0)["index"]

        mutate("master index gap", "contiguous", callback=check_master_index_gap)
        width_ir = deep_copy(ir)
        lookup(width_ir.get("targets"), 0).get("endpoint")["data_width"] = 64
        expect_error(contract, width_ir, "IR width mismatch", "differs from resolved IR")
        negatives.append("IR width mismatch")
        with temporary("socgen-simulation-contract-") as root:
            paths = list(dig(contract, "design", "filelists").values()) + [
                dig(contract, "firmware", "build_contract")
            ]
            paths = paths + [
                "generated/unit_soc_design_top.sv",
                "generated/unit_soc_tb_bindings.sv",
                "generated/simulation_contract.yaml",
                "resolved_ir.yaml",
            ]
            for path in paths:
                make_directory(os.path.dirname(os.path.join(root, path)))
                Path(os.path.join(root, path)).write_text("fixture\n")
            Path(os.path.join(root, "lock.yaml")).write_text(
                yaml_text({"outputs": dict.fromkeys(paths, "0" * 64)})
            )
            simulation_contract_validator.validate(contract, ir=ir, output_root=root)
            lock = read_yaml_text(Path(os.path.join(root, "lock.yaml")).read_text())
            delete(lock.get("outputs"), "design.f")
            Path(os.path.join(root, "lock.yaml")).write_text(yaml_text(lock))
            expect_error(
                contract, ir, "unlocked filelist", "not covered by lock.yaml", output_root=root
            )
            negatives.append("unlocked filelist")
        print(
            f"SOCGEN_SIMULATION_CONTRACT_VALIDATOR_PASS deterministic=1 frozen=1 negatives={len(negatives)}"
        )
