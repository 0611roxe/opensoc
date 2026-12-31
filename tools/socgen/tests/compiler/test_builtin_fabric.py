import os
import re
import sys
import unittest
from pathlib import Path

from socgen.lib.support import (
    absolute_path,
    difference,
    grep,
    lookup,
    read_yaml_file,
    realpath,
    split_text,
    stringify,
    unique,
    yaml_text,
)
from socgen.tests.helpers import csv_rows, make_directory, run_command, temporary


class TestBuiltinFabric(unittest.TestCase):
    def test_axi_id_widening_and_remapping_on_both_sides(self):
        with temporary() as tmp:
            doc = read_yaml_file("soc/configs/project_base.yaml")
            config = Path(tmp) / "ids.yaml"
            output = Path(tmp) / "generated_ids"
            doc["name"] = "ids"
            for master, target in [(3, 5), (6, 5), (5, 6), (5, 3)]:
                with self.subTest(master=master, target=target):
                    doc["masters"][0]["id_width"] = master
                    doc["targets"]["boot_memory"]["id_width"] = target
                    config.write_text(yaml_text(doc))
                    log, status = run_command(
                        sys.executable,
                        "tools/socgen/socgen.py",
                        "--config",
                        str(config),
                        "--out",
                        str(output),
                    )
                    self.assertEqual(status, 0, log)
                    incoming, outgoing = (master, 5) if master != 5 else (5, target)
                    endpoint = "master_core" if master != 5 else "target_boot_memory"
                    chain = (output / f"generated/ids_{endpoint}_chain.sv").read_text()
                    self.assertIn(f".InIdWidth({incoming}), .OutIdWidth({outgoing})", chain)
                    if incoming > outgoing:
                        self.assertIn("ocn_axi_id_remap", chain)
                        self.assertIn(f".MaxUniqueIds({min(32, 1 << outgoing)})", chain)
                    else:
                        self.assertIn("ocn_axi_id_width_adapter", chain)
                    smoke = (output / "generated/ids_typed_chain_smoke.sv").read_text()
                    self.assertIn(f".DataWidth(32), .IdWidth({master})", smoke)

    def test_runtime_clock_follows_master_ingress(self):
        with temporary() as tmp:
            base = "soc/configs/project_base.yaml"
            master = read_yaml_file(base)["masters"][0]
            config = Path(tmp) / "runtime.yaml"
            output = Path(tmp) / "products"
            doc = {
                "base_config": os.path.relpath(base, tmp),
                "name": "runtime",
                "masters": [master],
                "verification": {"runtime_mode": "outstanding_read"},
            }
            args = (
                sys.executable,
                "tools/socgen/socgen.py",
                "--config",
                str(config),
                "--out",
                str(output),
            )
            for domain, clock in (("fabric", "clk"), ("ahb", "runtime_source_clk")):
                with self.subTest(domain=domain):
                    master["clock_domain"] = domain
                    config.write_text(yaml_text(doc))
                    log, status = run_command(*args)
                    self.assertEqual(status, 0, log)
                    smoke = (output / "generated/runtime_typed_chain_smoke.sv").read_text()
                    self.assertIn(f".master_core_clk_i({clock})", smoke)
                    self.assertIn(
                        f".clk_i({clock}), .rst_ni(rst_n), .axi(master_core_endpoint)", smoke
                    )
                    self.assertEqual("logic runtime_source_clk" in smoke, domain != "fabric")
            doc["verification"]["runtime_mode"] = "write_protocol"
            config.write_text(yaml_text(doc))
            log, status = run_command(*args)
            self.assertNotEqual(status, 0)
            self.assertIn("write_sanitizer_enable=true", log)
            master["performance"] = {"write_sanitizer_enable": True}
            config.write_text(yaml_text(doc))
            log, status = run_command(*args)
            self.assertEqual(status, 0, log)

    def test_direct_apb_runtime_on_wide_fabric(self):
        with temporary() as tmp:
            config = Path(tmp) / "narrow.yaml"
            output = Path(tmp) / "products"
            fabric = read_yaml_file("soc/configs/fabric.yaml")
            fabric["base_config"] = os.path.relpath("soc/configs/project_base.yaml", tmp)
            fabric["name"] = "narrow"
            fabric["fabric"] = {"data_width": 64}
            fabric["masters"][0]["data_width"] = 64
            fabric["verification"].update(runtime_iterations=4, runtime_region="registers")
            config.write_text(yaml_text(fabric))
            log, status = run_command(
                sys.executable,
                "tools/socgen/socgen.py",
                "--config",
                str(config),
                "--out",
                str(output),
            )
            self.assertEqual(status, 0, log)
            smoke = (output / "generated/narrow_typed_chain_smoke.sv").read_text()
            self.assertIn(".DataValue(64'h6400000164000001)", smoke)
            self.assertIn(".apb(target_registers_endpoint)", smoke)
            self.assertIn("ocn_platform_apb4_reg_target", smoke)

    def test_retry_after_invalid_runtime_region(self):
        with temporary() as tmp:
            config = Path(tmp) / "retry.yaml"
            output = Path(tmp) / "products"
            base = os.path.relpath("soc/configs/fabric.yaml", tmp)
            doc = {
                "name": "retry",
                "base_config": base,
                "verification": {"runtime_region": "absent"},
            }
            args = (
                sys.executable,
                "tools/socgen/socgen.py",
                "--config",
                str(config),
                "--out",
                str(output),
            )
            config.write_text(yaml_text(doc))
            log, status = run_command(*args)
            self.assertNotEqual(status, 0)
            self.assertIn("SOCGEN-E100", log)
            self.assertIn("typed runtime region absent is absent", log)
            self.assertFalse(output.exists())
            doc["verification"]["runtime_region"] = "boot_memory"
            config.write_text(yaml_text(doc))
            log, status = run_command(*args)
            self.assertEqual(status, 0, log)
            previous = {p: p.read_bytes() for p in output.rglob("*") if p.is_file()}
            doc["verification"]["runtime_region"] = "absent"
            config.write_text(yaml_text(doc))
            log, status = run_command(*args)
            self.assertNotEqual(status, 0)
            self.assertEqual(
                previous, {p: p.read_bytes() for p in output.rglob("*") if p.is_file()}
            )

    def test_contract(self):
        make_directory("build/socgen_test")
        with temporary("fabric-", absolute_path("build/socgen_test")) as out:
            for args in [["--config", "soc/configs/fabric.yaml", "--out", out], ["--verify", out]]:
                (log, status) = run_command(sys.executable, "tools/socgen/socgen.py", *args)
                if status != 0:
                    self.fail(log)
            manifest = read_yaml_file("soc/ip/cdc_por.yaml")
            inputs = [
                lookup(split_text(line), -1)
                for line in Path(os.path.join(out, "source_manifest.sha256"))
                .read_text()
                .splitlines()
            ]
            missing = difference(
                ["soc/ip/cdc_por.yaml", *manifest["headers"], *manifest["sources"]], inputs
            )
            if missing:
                self.fail(
                    f"missing CDC/POR input hashes: {stringify(', '.join(map(stringify, missing)))}"
                )
            for file in ["design.f", "verilator.f", "vivado.f"]:
                paths = [
                    realpath(p, out)
                    for p in grep(
                        Path(os.path.join(out, file)).read_text().splitlines(), re.compile("\\.sv$")
                    )
                ]
                if unique(paths) != paths:
                    self.fail(f"duplicate RTL in {file}")
                for path in manifest["sources"]:
                    if realpath(path) not in paths:
                        self.fail(f"missing {path} in {file}")
                if file == "design.f" and any("/sim/tb/" in path for path in paths):
                    self.fail("testbench leaked into design.f")
            routes = csv_rows(os.path.join(out, "generated/connectivity.csv"))
            routes = {row.get("target"): split_text(row.get("bridge_chain"), "|") for row in routes}
            if "axi_ingress_cdc" not in routes["boot_memory"]:
                self.fail("missing AXI ingress CDC")
            if "axi_lite_to_apb4_cdc" not in routes["registers"]:
                self.fail("missing APB4 CDC")
        print("SOCGEN_BUILTIN_FABRIC_PASS")
