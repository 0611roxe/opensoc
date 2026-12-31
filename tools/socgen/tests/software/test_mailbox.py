import unittest

from socgen.lib.contracts import simulation_contract
from socgen.lib.diagnostics import Error
from socgen.lib.emitters import project_simulation_emitter, software_emitter
from socgen.lib.project.project_schema_validator import validate_mailbox


class TestMailbox(unittest.TestCase):
    def setUp(self):
        self.mailbox = {"memory": "zram", "offset": 12, "value": 1, "fail_value": 2}
        self.memories = {
            "boot": {"role": "boot", "size": 4096, "address": {"mode": "fixed", "value": 4096}},
            "aram": {"role": "data", "size": 4096},
            "zram": {"role": "data", "size": 4096},
        }
        self.resolution = {
            "memories": self.memories,
            "instances": [
                {
                    "name": name,
                    "base": base,
                    "parameters": {"hart_count": 1, "target_count": 1, "source_count": 4},
                }
                for name, base in (("timer", 0x1000), ("plic", 0x2000), ("console", 0x3000))
            ],
            "software_contract": {"pass_mailbox": self.mailbox},
            "system_roles": {
                "console_uart": {"primary": "console"},
                "interrupt_controller": {"instance": "plic"},
                "timer_software_interrupt": {"instance": "timer"},
            },
            "master_instance": {"error_response": "fail_closed"},
        }
        self.ir = {
            "source_contract": {"project_resolution": self.resolution},
            "fabric": {"address_width": 32},
            "regions": [
                {"name": "aram", "target": "a", "start": 16384, "end": 20480},
                {"name": "zram", "target": "z", "start": 0, "end": 4096},
            ],
            "targets": [{"name": "z", "endpoint": {"data_width": 64}}],
            "interrupts": [{"owner": "console", "source": 1}],
        }

    def test_header_and_rtl_use_named_memory_even_at_zero(self):
        observer = simulation_contract.mailbox_observer(self.ir, self.resolution)
        self.assertEqual(observer["target"], "z")
        monitor = project_simulation_emitter.mailbox_contract(
            self.ir, {"observers": {"mailbox": observer}}
        )
        self.assertEqual(monitor["address"], 12)
        self.assertIn("i_memory_z.i_memory.memory[1][32 +: 32]", monitor["expression"])
        header = software_emitter.platform_header(self.ir)
        self.assertIn("SOCGEN_PASS_MAILBOX_ADDRESS UINT32_C(0x0000000C)", header)
        self.assertIn("SOCGEN_DATA_MEMORY_BASE UINT32_C(0x00004000)", header)

    def test_reject_ambiguous_result_and_insufficient_diagnostic_space(self):
        for invalid in ({"offset": 8}, {"offset": 13}, {"offset": 4096}, {"fail_value": 1}):
            with self.subTest(invalid=invalid), self.assertRaises(Error):
                validate_mailbox({**self.mailbox, **invalid}, self.memories)
        self.assertEqual(validate_mailbox(self.mailbox, self.memories), self.mailbox)

    def test_reject_missing_or_inconsistent_mapping(self):
        for invalid in ({"memory": "absent"}, {"offset": 4094}, {"target": "a"}):
            with self.subTest(invalid=invalid), self.assertRaises(simulation_contract.Error):
                simulation_contract.mailbox_region(self.ir, {**self.mailbox, **invalid})
