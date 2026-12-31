import json
import os
import sys
import unittest
from pathlib import Path

from socgen.lib.support import (
    absolute_path,
    glob_paths,
    inspect_value,
    lookup,
    read_yaml_file,
    split_text,
    stringify,
)
from socgen.tests.helpers import make_directory, run_command, temporary


class TestTopologyOnly(unittest.TestCase):
    def test_contract(self):
        ROOT = absolute_path("../../../..", os.path.dirname(__file__))
        BUILD = os.path.join(ROOT, "build", "socgen_test")
        make_directory(BUILD)

        def compile(*args, success=True):
            (result, status) = run_command(
                {"PATH": ""}, sys.executable, "tools/socgen/socgen.py", *args, chdir=ROOT
            )
            if (status == 0) != success:
                self.fail(
                    f"unexpected compiler status for {inspect_value(args)}\n{stringify(result)}"
                )
            return result

        with temporary("topology-", BUILD) as dir:
            dest = os.path.join(dir, "artifacts")
            compile("--config", "soc/configs/topology.yaml", "--out", dest)
            compile("--verify", dest)
            generated = os.path.join(dest, "generated")
            providers = json.loads(
                Path(os.path.join(generated, "soc_provider_manifest.json")).read_text()
            )
            for key in ["instances", "ip_manifests", "master_implementations"]:
                if providers[key]:
                    self.fail(f"unexpected provider in {key}")
            ir = read_yaml_file(os.path.join(dest, "resolved_ir.yaml"))
            if ir["configuration_abi"]:
                self.fail("unexpected register ABI")
            if glob_paths(os.path.join(generated, "*_ocn_cfg.*")):
                self.fail("unexpected configuration driver")
            paths = [
                lookup(split_text(line), -1)
                for line in Path(os.path.join(dest, "source_manifest.sha256"))
                .read_text()
                .splitlines()
            ]
            if any(path.startswith(("rtl/", "software/", "soc/ip/")) for path in paths):
                self.fail("design inputs leaked into topology")
            header = os.path.join(generated, "topology.h")
            if "SOCGEN_REGION_WINDOW_B_START 0x20000000u" not in Path(header).read_text():
                self.fail("missing window address")
            with open(header, "a") as file:
                print("corrupt", file=file)
            compile("--verify", dest, success=False)
        print("SOCGEN_TOPOLOGY_ONLY_PASS providers=0 simulator_required=0 tamper_rejected=1")
