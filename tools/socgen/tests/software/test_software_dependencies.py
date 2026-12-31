import unittest
from pathlib import Path

from socgen.lib.artifacts import firmware_cache_key, software_dependencies
from socgen.lib.diagnostics import Error
from socgen.lib.support import yaml_text
from socgen.tests.helpers import ROOT, temporary


class TestSoftwareDependencies(unittest.TestCase):
    def test_include_search_follows_later_lines_and_ignores_comments(self):
        with temporary() as tmp:
            root = Path(tmp)
            (root / "include").mkdir()
            (root / "main.c").write_text(
                '/* comment\n#include "absent.h"\n*/\n#include <stdint.h>\n'
                '#include "socgen_platform.h"\n#include \\\n"api.h"\n'
            )
            (root / "include/api.h").write_text('#pragma once\n#include "detail.h"\n')
            (root / "include/detail.h").write_text('#include "api.h"\n')
            self.assertEqual(
                software_dependencies.collect(
                    root=root, sources=["main.c"], include_dirs=["include"]
                ),
                ["include/api.h", "include/detail.h", "main.c"],
            )
            (root / "include/detail.h").write_text('// not a directive\n#include "missing.h"\n')
            with self.assertRaisesRegex(Error, "missing.h"):
                software_dependencies.collect(
                    root=root, sources=["main.c"], include_dirs=["include"]
                )

    def test_assembly_includes_and_binary_inputs_survive_revalidation(self):
        with temporary() as tmp:
            root = Path(tmp)
            (root / "boot.S").write_text('.section .text\n.include "startup.inc"\n')
            (root / "startup.inc").write_text('nop; .incbin "rom.bin", 0, 1\n')
            (root / "rom.bin").write_bytes(bytes([255]))
            contract = {"startup": "boot.S", "sources": []}
            self.assertEqual(
                software_dependencies.contract_inputs(root=root, contract=contract),
                ["boot.S", "rom.bin", "startup.inc"],
            )
            with self.assertRaisesRegex(Error, "regenerate"):
                software_dependencies.verify_contract(root=root, contract=contract)
            contract["headers"] = ["rom.bin", "startup.inc"]
            software_dependencies.verify_contract(root=root, contract=contract)

    def test_header_change_invalidates_firmware_cache_key(self):
        with temporary() as tmp:
            product = Path(tmp)
            generated = product / "generated"
            generated.mkdir()
            startup = product / "start.S"
            startup.write_text('.text\n#include "local.h"\n')
            header = product / "local.h"
            header.write_text("#define OFFSET 16\n")
            contract = {
                "schema": 1,
                "project_schema": 2,
                "startup": str(startup.relative_to(ROOT)),
                "sources": [],
            }
            (generated / "build_contract.yaml").write_text(yaml_text(contract))
            for name in ("socgen_platform.h", "socgen_irqs.h", "socgen_linker.ld"):
                (generated / name).touch()
            key = firmware_cache_key.calculate(product, ROOT, "test")
            header.write_text("#define OFFSET 32\n")
            self.assertNotEqual(key, firmware_cache_key.calculate(product, ROOT, "test"))

    def test_include_resolution_stays_within_repository(self):
        with temporary() as tmp:
            root = Path(tmp) / "project"
            root.mkdir()
            (root.parent / "outside.h").write_text("")
            (root / "link.h").symlink_to(root.parent / "outside.h")
            for include in ('"../outside.h"', '"link.h"', "DYNAMIC"):
                with self.subTest(include=include), self.assertRaises(Error):
                    (root / "main.c").write_text(f"// c\n#include {include}\n")
                    software_dependencies.collect(root=root, sources=["main.c"])
