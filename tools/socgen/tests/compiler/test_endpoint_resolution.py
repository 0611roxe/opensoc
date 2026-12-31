import unittest

from socgen.lib.compiler.config_values import Fabric
from socgen.lib.compiler.endpoint_resolution import (
    bind_target_providers,
    resolve_endpoints,
)
from socgen.lib.compiler.input_resolution import _normalized_manifest
from socgen.lib.diagnostics import Error
from socgen.lib.support import read_yaml_file


class EndpointResolution(unittest.TestCase):
    def setUp(self):
        self.config = read_yaml_file("soc/configs/project_base.yaml")
        self.fabric = Fabric.parse(self.config["fabric"])
        self.manifest = read_yaml_file("soc/ip/fabric/ocn_generic_fabric_generated_tb.yaml")
        self.manifest["target_bindings"] = []

    def endpoints(self):
        return resolve_endpoints(self.config, self.fabric, "typed_fabric")

    def bind(self, *manifests):
        return bind_target_providers(
            self.endpoints().targets, list(manifests), ["simulation"], "typed_fabric"
        )

    def test_typed_values_and_original_record_are_independent(self):
        target = self.config["targets"]["boot_memory"]
        target["data_width"] = "0x20"
        endpoints = self.endpoints()
        target["data_width"] = 64
        parsed = endpoints.targets["boot_memory"]
        self.assertEqual(parsed.data_width, 32)
        self.assertEqual(parsed.reset_owner, "external")
        self.assertEqual(parsed.record["data_width"], "0x20")
        self.assertEqual(parsed.planner_input()["direction"], "target")
        with self.assertRaises(TypeError):
            endpoints.targets.clear()
        with self.assertRaises(TypeError):
            parsed.record["protocol"] = "apb4"

    def test_binding_inherits_class_capabilities_without_mutating_the_manifest(self):
        binding = {
            "target": "boot_memory",
            "protocol": "axi4",
            "data_width": 32,
            "clock_domain": "fabric",
        }
        ports = {"name": "ports", "target_bindings": [binding]}
        classes = self.bind(self.manifest)
        providers = self.bind(ports, self.manifest)
        provider = providers["boot_memory"]
        self.assertEqual(provider.name, "ports+" + classes["boot_memory"].name)
        self.assertEqual(provider.capabilities, classes["boot_memory"].capabilities)
        result = _normalized_manifest(ports, providers)
        self.assertEqual(result["target_bindings"][0]["capabilities"], provider.capabilities)
        self.assertNotIn("capabilities", binding)
        binding["capabilities"] = provider.capabilities
        self.assertEqual(self.bind(ports)["boot_memory"].name, "ports")
        binding["data_width"] = 64
        with self.assertRaisesRegex(Error, "width mismatches IP manifest"):
            self.bind(ports)

    def test_missing_and_ambiguous_providers(self):
        with self.assertRaisesRegex(Error, "is undefined"):
            self.bind()
        with self.assertRaisesRegex(Error, "is ambiguous"):
            self.bind(self.manifest, {**self.manifest, "name": "other"})

    def test_invalid_transaction_limits_identify_the_property(self):
        target = self.config["targets"]["boot_memory"]
        for name, value in (
            ("max_outstanding", None),
            ("max_burst_length", -1),
            ("burst_types", 2),
        ):
            target["transaction"] = {name: value}
            with self.subTest(name=name), self.assertRaisesRegex(Error, f"transaction.{name}"):
                self.bind(self.manifest)
