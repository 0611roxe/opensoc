import os
import unittest
from pathlib import Path

import socgen.lib.catalog.provider_resolver as provider_resolver
import socgen.lib.compiler.config_loader as config_loader
import socgen.lib.compiler.schema_validator as schema_validator
import socgen.lib.diagnostics as diagnostics
from socgen.lib.support import dig, yaml_text
from socgen.tests.helpers import temporary


class TestConfigPipeline(unittest.TestCase):
    def test_boolean_is_not_a_schema_version(self):
        with self.assertRaisesRegex(diagnostics.Error, "unsupported schema"):
            schema_validator.validate_top_level({"schema": True})

    def test_inheritance_preserves_source_order_and_replaces_lists(self):
        with temporary() as tmp:
            root = Path(tmp)
            (root / "sub").mkdir()
            base = root / "base.yaml"
            mid = root / "sub/mid.yaml"
            child = root / "sub/child.yaml"
            base.write_text("fabric: {width: 32, ids: [1, 2]}\nowner: demo\n")
            mid.write_text("base_config: ../base.yaml\nfabric: {width: 64}\n")
            child.write_text("base_config: mid.yaml\nfabric: {ids: [3]}\nowner: null\n")
            document = config_loader.load(child, root=root)
            self.assertEqual(document.sources, [str(base), str(mid), str(child)])
            self.assertEqual(document.config["fabric"], {"width": 64, "ids": [3]})
            self.assertIsNone(document.config["owner"])

    def test_base_config_cannot_leave_the_root_via_symlink(self):
        with temporary() as tmp:
            outer = Path(tmp)
            root = outer / "repo"
            root.mkdir()
            (outer / "base.yaml").write_text("name: external\n")
            (root / "base.yaml").symlink_to(outer / "base.yaml")
            child = root / "child.yaml"
            child.write_text("base_config: base.yaml\n")
            with self.assertRaisesRegex(diagnostics.Error, "must stay inside repository") as caught:
                config_loader.load(child, root=root)
            self.assertEqual(caught.exception.code, "SOCGEN-E102")

    def test_contract(self):
        with temporary("socgen_config_pipeline") as root:
            base = os.path.join(root, "base.yaml")
            child = os.path.join(root, "child.yaml")
            Path(base).write_text(
                yaml_text(
                    {
                        "schema": 1,
                        "name": "base",
                        "backend": "typed_fabric",
                        "fabric": {"data_width": 64},
                        "masters": [],
                        "targets": {},
                        "regions": [],
                        "software": {},
                        "features": {"qos": {"enabled": False}},
                        "platform": {"type": "xilinx", "board": "test_board"},
                    }
                )
            )
            Path(child).write_text(
                yaml_text(
                    {
                        "base_config": "base.yaml",
                        "name": "child",
                        "features": {"qos": {"enabled": True}},
                        "provider_modes": ["simulation", "synthesis"],
                    }
                )
            )
            (loaded, sources) = config_loader.load(child, root=root)
            if sources != [base, child]:
                self.fail("config inheritance source closure mismatch")
            if dig(loaded, "features", "qos", "enabled") != True:
                self.fail("config deep merge mismatch")
            if dig(loaded, "fabric", "data_width") != 64:
                self.fail("config inherited field missing")
            if dig(loaded, "platform", "board") != "test_board":
                self.fail("config inherited platform missing")
            top = schema_validator.validate_top_level(loaded)
            if top != {"schema": 1, "name": "child", "backend": "typed_fabric"}:
                self.fail("schema validation mismatch")
            if provider_resolver.modes(loaded) != ["simulation", "synthesis"]:
                self.fail("provider mode resolution mismatch")
            platform_free = os.path.join(root, "platform_free.yaml")
            Path(platform_free).write_text(
                yaml_text({"base_config": "base.yaml", "name": "platform_free", "platform": None})
            )
            platform_free_loaded = config_loader.load(platform_free, root=root)[0]
            if platform_free_loaded.get("platform") is not None:
                self.fail("platform null did not override inherited platform")
            cycle_a = os.path.join(root, "cycle_a.yaml")
            cycle_b = os.path.join(root, "cycle_b.yaml")
            Path(cycle_a).write_text(yaml_text({"base_config": "cycle_b.yaml"}))
            Path(cycle_b).write_text(yaml_text({"base_config": "cycle_a.yaml"}))
            try:
                config_loader.load(cycle_a, root=root)
                self.fail("configuration cycle unexpectedly passed")
            except diagnostics.Error as error:
                if error.code != "SOCGEN-E102":
                    self.fail("configuration cycle error code mismatch")
            try:
                provider_resolver.modes({"provider_modes": ["simulation", "simulation"]})
                self.fail("duplicate provider mode unexpectedly passed")
            except diagnostics.Error as error:
                if error.code != "SOCGEN-E310":
                    self.fail("provider error code mismatch")
        print("SOCGEN_CONFIG_PIPELINE_PASS inheritance=1 schema=1 provider=1 negatives=2")
