"""Exercise manifest dispatch without depending on an installed IP package."""

import unittest
from pathlib import Path
from tempfile import TemporaryDirectory

from socgen.lib.compiler.integration_profiles import resolve_integration_profiles
from socgen.lib.compiler.manifest_loader import load_ip_manifests
from socgen.lib.diagnostics import Error
from socgen.lib.support import yaml_text
from socgen.tests.helpers import ROOT


class ManifestLoader(unittest.TestCase):
    def setUp(self):
        base = ROOT / "build/socgen/tests"
        base.mkdir(parents=True, exist_ok=True)
        temp = TemporaryDirectory(dir=base)
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        (self.root / "rtl").mkdir()
        (self.root / "rtl/device.sv").write_text("module device; endmodule\n")
        (self.root / "rtl/params.svh").write_text("// shared definitions\n")

    def manifest(self, name, kind="rtl", **fields):
        path = f"{name}.yaml"
        data = {"schema": 1, "kind": kind, "name": name, **fields}
        (self.root / path).write_text(yaml_text(data))
        return path

    def test_filelist_and_profile_sources(self):
        (self.root / "rtl/files.f").write_text("device.sv\nparams.svh\ndevice.sv\n")
        rtl = self.manifest("rtl_files", source_filelists=[{"filelist": "rtl/files.f"}])
        profile = self.manifest(
            "local_profile",
            "integration_profile",
            profile_version=1,
            tool={"vendor": "test", "simulator": "local", "language": "sv"},
            source_groups=[
                {"name": "logic", "root": "workspace", "files": ["rtl/device.sv", "rtl/params.svh"]}
            ],
        )
        device, integration = load_ip_manifests(self.root, [rtl, profile])
        self.assertEqual(device["sources"], ["rtl/device.sv"])
        self.assertEqual(device["profile_dependencies"], ["rtl/files.f", "rtl/params.svh"])
        self.assertEqual(integration["sources"], ["rtl/device.sv"])
        self.assertEqual(integration["profile_dependencies"], ["rtl/params.svh"])
        resolved = resolve_integration_profiles(
            str(self.root), [integration["integration_profile"]]
        )
        self.assertEqual(len(resolved), 1)

    def test_order_and_unique_names_across_kinds(self):
        first = self.manifest("z_device")
        second = self.manifest("a_model", "simulation")
        entries = load_ip_manifests(self.root, [first, second])
        self.assertEqual([item["name"] for item in entries], ["z_device", "a_model"])
        (self.root / second).write_text("name: z_device\nschema: 1\nkind: simulation\n")
        with self.assertRaisesRegex(Error, "duplicate IP manifest z_device"):
            load_ip_manifests(self.root, [first, second])

    def test_invalid_master_and_missing_source(self):
        bad = self.manifest(
            "master",
            "master_implementation_provider",
            master_implementation={"compatible_masters": []},
        )
        with self.assertRaisesRegex(Error, "compatible_masters is empty"):
            load_ip_manifests(self.root, [bad])
        missing = self.manifest("missing", sources=["rtl/missing.sv"])
        with self.assertRaisesRegex(Error, "source does not exist"):
            load_ip_manifests(self.root, [missing])
