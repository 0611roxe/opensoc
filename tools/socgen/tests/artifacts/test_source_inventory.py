import os
import unittest
from pathlib import Path

import socgen.lib.artifacts.source_inventory as source_inventory
import socgen.lib.diagnostics as diagnostics
from socgen.lib.support import dig, file_hash
from socgen.tests.helpers import temporary


class TestSourceInventory(unittest.TestCase):
    def test_contract(self):
        with temporary("socgen_source_inventory_") as root:
            for name in ["a", "b", "c", "d", "e", "f", "g", "h", "i", "j", "k", "l"]:
                Path(os.path.join(root, name)).write_text(f"{name}\n")
            override = os.path.join(root, "override")
            Path(override).write_text("override\n")
            manifest = {"path": "c", "sources": ["d", "a"], "profile_dependencies": ["e"]}
            master = {
                "sources": {"simulation": ["f", "a"], "synthesis": ["g"]},
                "dependencies": ["h"],
            }
            arguments = {
                "root": root,
                "software_paths": ["a", "b"],
                "integration_sources": ["b", "c"],
                "config_sources": ["d"],
                "ip_manifests": [manifest],
                "master_implementations": [master],
                "provider_modes": ["simulation", "synthesis"],
                "configuration_inputs": ["i"],
                "generator_components": ["j", "a"],
                "reference_map": "k",
                "adapter_catalog": "l",
                "source_overrides": {"i": override},
                "extra_sources": ["a"],
            }
            first = source_inventory.build(**arguments)
            second = source_inventory.build(**arguments)
            expected = ["a", "b", "c", "d", "e", "f", "g", "h", "k", "l", "i", "j"]
            if first["paths"] != expected:
                self.fail("source inventory order or deduplication mismatch")
            if first != second:
                self.fail("source inventory is nondeterministic")
            if dig(first, "digests", "i") != file_hash(override):
                self.fail("source override digest was not used")
            try:
                first["paths"].append("mutation")
                self.fail("source inventory paths are mutable")
            except TypeError:
                pass
            try:
                source_inventory.build(**{**arguments, **{"extra_sources": ["missing"]}})
                self.fail("missing source unexpectedly passed")
            except diagnostics.Error as error:
                if error.code != "SOCGEN-E701":
                    self.fail("missing source diagnostic mismatch")
            try:
                source_inventory.build(**{**arguments, **{"extra_sources": ["../escape"]}})
                self.fail("escaping source unexpectedly passed")
            except diagnostics.Error as error:
                if error.code != "SOCGEN-E701":
                    self.fail("escaping source diagnostic mismatch")
        print(
            "SOCGEN_SOURCE_INVENTORY_PASS order=12 deterministic=1 override=1 frozen=2 negatives=2"
        )
