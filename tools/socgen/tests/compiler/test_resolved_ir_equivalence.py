import copy
import sys
import unittest
from pathlib import Path

from socgen.lib.compiler import (
    compiler,
    generator_application,
    input_resolution,
    soc_ir,
)
from socgen.lib.compiler.generation_metadata import generator_components
from socgen.lib.compiler.semantic_fingerprint import compare
from socgen.lib.support import file_hash, read_yaml_file
from socgen.tests.helpers import ROOT, csv_rows, run_command, temporary


class Equivalence(unittest.TestCase):
    def test_plan_and_configuration_must_agree_before_emission(self):
        request = compiler.prepare(["--config", "soc/configs/fabric.yaml"], root=str(ROOT))
        inputs = input_resolution.resolve(
            request, root=str(ROOT), components=generator_components(request.generator_profile)
        )
        with self.assertRaises(TypeError):
            inputs.manifests[0]["name"] = "changed"
        with self.assertRaises(TypeError):
            inputs.source_digests.clear()
        original = generator_application._plan(inputs).fabric_plan
        for field in ("masters", "targets", "regions", "paths"):
            with self.subTest(field=field):
                plan = copy.deepcopy(original)
                plan[field].pop()
                with self.assertRaisesRegex(soc_ir.Error, "missing|path count"):
                    soc_ir.build(normalized=inputs.config, fabric_plan=plan)
        for field, key in (
            ("targets", "index"),
            ("paths", "master_index"),
            ("paths", "target_index"),
            ("paths", "region_index"),
        ):
            with self.subTest(field=field, key=key):
                plan = copy.deepcopy(original)
                plan[field][0][key] = 42
                with self.assertRaisesRegex(soc_ir.Error, "index"):
                    soc_ir.build(normalized=inputs.config, fabric_plan=plan)
        plan = copy.deepcopy(original)
        plan["targets"].append(plan["targets"][0])
        with self.assertRaisesRegex(soc_ir.Error, "duplicate"):
            soc_ir.build(normalized=inputs.config, fabric_plan=plan)
        self.assertEqual(
            len(soc_ir.build(normalized=inputs.config, fabric_plan=original)["targets"]), 2
        )

    def test_repeat_generation(self):
        with temporary() as tmp:
            for name in ("topology", "fabric"):
                with self.subTest(name=name):
                    self.check_generation(Path(tmp), name)

    def check_generation(self, root, name):
        left, right = root / "a" / name, root / "b" / name
        for out in (left, right):
            log, status = run_command(
                sys.executable,
                ROOT / "tools/socgen/socgen.py",
                "--config",
                ROOT / f"soc/configs/{name}.yaml",
                "--out",
                out,
            )
            self.assertEqual(status, 0, log)
        # An emitter adding a new file must automatically include it in verification.
        products = {
            path.relative_to(left).as_posix(): file_hash(path)
            for path in left.rglob("*")
            if path.is_file() and path != left / "lock.yaml"
        }
        self.assertEqual(read_yaml_file(left / "lock.yaml")["outputs"], products)
        self.assertTrue(compare(left, right)["equivalent"])
        for file in left.rglob("*"):
            if file.is_file() and file.name not in (
                "lock.yaml",
                "manifest.tsv",
                "source_manifest.sha256",
            ):
                self.assertEqual(
                    file.read_bytes(), (right / file.relative_to(left)).read_bytes(), str(file)
                )
        ir = read_yaml_file(left / "resolved_ir.yaml")
        config = read_yaml_file(left / "normalized.yaml")
        for kind in ("masters", "targets", "regions"):
            self.assertEqual(len(ir[kind]), len(config[kind]))
            for i, entry in enumerate(ir[kind]):
                self.assertEqual(i, entry["index"])
        for index, row in enumerate(csv_rows(left / "generated/address_map.csv")):
            region = ir["regions"][index]
            self.assertEqual(
                list(row.values()),
                [
                    str(index),
                    region["name"],
                    region["target"],
                    f"0x{region['start']:08x}",
                    f"0x{region['end']:08x}",
                    "|".join(region["access"]),
                ],
            )
        for index, row in enumerate(csv_rows(left / "generated/connectivity.csv")):
            path = ir["paths"][index]
            self.assertEqual(
                list(row.values()),
                [
                    path["master"],
                    path["region"],
                    path["target"],
                    "|".join(path["bridges"]),
                    str(int(path["cdc"])),
                    str(int(path["cdc_required"])),
                ],
            )
        plan = left / "generated/fabric_plan.yaml"
        if plan.is_file():
            doc = read_yaml_file(plan)
            for kind, field in (("masters", "ingress_adapters"), ("targets", "target_adapters")):
                for entry in doc[kind]:
                    resolved = ir[kind][entry["index"]]
                    self.assertEqual(
                        (resolved["name"], resolved["adapter_chain"]), (entry["id"], entry[field])
                    )
        with (right / "generated/address_map.csv").open("a") as f:
            f.write("tampered\n")
        self.assertFalse(compare(left, right)["equivalent"])
