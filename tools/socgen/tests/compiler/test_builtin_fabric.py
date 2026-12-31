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
)
from socgen.tests.helpers import csv_rows, make_directory, run_command, temporary


class TestBuiltinFabric(unittest.TestCase):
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
