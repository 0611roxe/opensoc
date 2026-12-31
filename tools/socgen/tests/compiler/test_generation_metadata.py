"""Pin the output inventory and target-ID rules for the compiler."""

import unittest
from pathlib import Path

from socgen.lib.compiler.config_values import Fabric
from socgen.lib.compiler.generation_metadata import OutputFiles
from socgen.lib.diagnostics import Error
from socgen.lib.support import content_hash
from socgen.tests.helpers import temporary


class GenerationMetadata(unittest.TestCase):
    def test_only_current_products_are_hashed(self):
        with temporary() as tmp:
            directory = Path(tmp)
            (directory / "stale.csv").write_text("old")
            files = OutputFiles(directory)
            files.generated({"new.sv": "module new_device; endmodule\n"})
            files.add("design.f", "generated/new.sv\n")
            self.assertEqual(
                files.publish(),
                {
                    "generated/new.sv": content_hash("module new_device; endmodule\n"),
                    "design.f": content_hash("generated/new.sv\n"),
                },
            )

    def test_conflicting_outputs_do_not_overwrite(self):
        with temporary() as tmp:
            files = OutputFiles(Path(tmp))
            files.add("generated/config.h", "original")
            for name in (
                "generated/./config.h",
                "generated/config.h",
                "lock.yaml",
                "allocation_lock.yaml",
                "project.yaml",
                "../other",
                str(Path(tmp) / "other"),
            ):
                with self.subTest(name=name), self.assertRaises(Error):
                    files.add(name, "conflict")
            self.assertFalse((Path(tmp) / "generated").exists())
            files.publish()
            self.assertEqual((Path(tmp) / "generated/config.h").read_text(), "original")

    def test_master_id_prefix_rounds_up(self):
        for count, prefix in [(1, 0), (2, 1), (3, 2), (4, 2), (5, 3), (8, 3)]:
            with self.subTest(master_count=count):
                widths = dict(
                    data_width=64, address_width=32, local_id_width=4, target_id_width=4 + prefix
                )
                Fabric.parse(widths).validate_target_id("typed_fabric", count)
                widths["target_id_width"] += 1
                with self.assertRaisesRegex(Error, f"target_id_width must be {4 + prefix}"):
                    Fabric.parse(widths).validate_target_id("typed_fabric", count)
