"""Verify recursive overlays independently of installed CPU and target catalogs."""

import unittest
from contextlib import ExitStack
from pathlib import Path
from unittest.mock import patch

from socgen.lib.diagnostics import Error
from socgen.lib.project import preset_overlay
from socgen.lib.support import yaml_text
from socgen.tests.helpers import temporary


class PresetOverlay(unittest.TestCase):
    def setUp(self):
        stack = ExitStack()
        self.addCleanup(stack.close)
        self.root = Path(stack.enter_context(temporary("preset-")))
        for subdir in ("projects", "presets"):
            (self.root / "soc" / subdir).mkdir(parents=True)

    def overlay(self, name, base, overrides):
        path = self.root / "soc/presets" / f"{name}.yaml"
        path.write_text(
            yaml_text(
                {
                    "preset_schema": 1,
                    "kind": "socgen_project_overlay",
                    "name": name,
                    "base": base,
                    "overrides": overrides,
                }
            )
        )
        return path

    def test_nested_overrides_and_source_order(self):
        base = self.root / "soc/projects/base.yaml"
        base.write_text(
            "schema: 2\nname: base\nmemories: {boot: {size: 32KiB, address: fixed:0x1000}}\n"
        )
        middle = self.overlay(
            "middle", "soc/projects/base.yaml", {"memories": {"boot": {"size": "64KiB"}}}
        )
        top = self.overlay("top", "soc/presets/middle.yaml", {"cpu": {"reset_vector": 4096}})
        # Isolate file expansion from the project schema, which requires a full SoC.
        with patch.object(
            preset_overlay.project_schema_validator, "validate", side_effect=lambda doc: doc
        ):
            result = preset_overlay.expand(top, root=self.root)
        project = result["project"]
        self.assertEqual(project["name"], "top")
        self.assertEqual(project["memories"]["boot"], {"size": "64KiB", "address": "fixed:0x1000"})
        self.assertEqual(project["cpu"]["reset_vector"], 4096)
        self.assertEqual(
            [entry["path"] for entry in result["sources"]],
            [str(p.relative_to(self.root)) for p in (base, middle, top)],
        )
        self.assertEqual(
            project["preset_provenance"]["overlay_sha256"], result["sources"][-1]["sha256"]
        )

    def test_cycle(self):
        path = self.overlay("loop", "soc/presets/loop.yaml", {})
        with self.assertRaisesRegex(Error, "overlay cycle"):
            preset_overlay.expand(path, root=self.root)
