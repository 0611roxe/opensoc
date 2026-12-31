import unittest
from unittest.mock import patch

from socgen.lib.catalog import software_provider_registry as registry
from socgen.lib.diagnostics import Error
from socgen.lib.emitters import software_devices as tables


class TestDeviceRegistry(unittest.TestCase):
    def test_single_order_for_entries_and_selftests(self):
        roles = {
            "console_uart": {"primary": "uart0"},
            "interrupt_controller": {"instance": "plic"},
            "timer_software_interrupt": {"instance": "clint"},
        }
        instances = []
        for name, provider, parameters in [
            ("uart0", "uart", {}),
            ("rom", "generic_memory", {"read_only": True}),
            ("plic", "riscv_plic", {"source_count": 7, "target_count": 1}),
            ("clint", "riscv_clint", {"hart_count": 1}),
            ("ram", "generic_memory", {}),
        ]:
            instances.append(
                {
                    "name": name,
                    "software_adapter": provider,
                    "base": 0,
                    "size": 4096,
                    "parameters": parameters,
                    "irq_sources": [2] if name == "uart0" else [],
                }
            )
        providers = {
            item["software_adapter"]: {"id": index + 1} for index, item in enumerate(instances)
        }
        with patch.object(registry, "PROVIDERS", providers):
            entries = tables.devices(registry.resolve(instances), "uart0")
        self.assertNotIn("software", instances[0])
        self.assertEqual(
            [entry.name for entry in entries], ["clint", "plic", "ram", "rom", "uart0"]
        )
        self.assertEqual((entries[1].parameter0, entries[1].parameter1), (7, 1))
        self.assertEqual(entries[2].flags, tables.WRITABLE | tables.MEMORY)
        self.assertEqual(entries[3].flags, tables.MEMORY)
        self.assertEqual(entries[4].flags, tables.PRIMARY_CONSOLE | tables.WRITABLE)
        self.assertEqual(entries[4].irq, 2)
        self.assertIn("UINT32_MAX", entries[0].initializer())
        tests = tables.selftests(entries, {"system_roles": roles})
        self.assertEqual([test.device for test in tests], [2, 4, 1, 0, 0])
        self.assertEqual(tests[2].auxiliary, 4)
        self.assertIn("SOCGEN_DEVICE_UART0_INDEX 4u", tables.devices_header(entries))
        self.assertIn("0x52001002", tables.registry_source(tests))

    def test_recorded_binding_must_agree_with_registry(self):
        with (
            patch.object(registry, "PROVIDERS", {"uart": {"id": 1}}),
            self.assertRaisesRegex(Error, "differs"),
        ):
            registry.resolve(
                [{"name": "console", "software_adapter": "uart", "software_binding": {}}]
            )

    def test_duplicate_and_boolean_provider_ids(self):
        with patch.object(
            registry.catalog_implementation, "contract", side_effect=lambda value: value
        ):
            entries = {name: {"software_adapter": name} for name in ("a", "b")}
            for invalid in (True, 2, 0):
                with (
                    self.subTest(invalid=invalid),
                    patch.object(registry, "PROVIDERS", {"a": {"id": invalid}, "b": {"id": 2}}),
                    self.assertRaisesRegex(Error, "unique and nonzero"),
                ):
                    registry.validate_catalog(entries)
