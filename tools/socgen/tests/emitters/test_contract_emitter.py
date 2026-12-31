import os
import sys
import unittest
from pathlib import Path

import socgen.lib.compiler.resolved_ir as resolved_ir
import socgen.lib.emitters.contract_emitter as contract_emitter
from socgen.lib.support import absolute_path, is_frozen, stringify
from socgen.tests.helpers import remove_tree, run_command


class TestContractEmitter(unittest.TestCase):
    def test_contract(self):
        ROOT = absolute_path("../../../..", os.path.dirname(__file__))
        GENERATOR = os.path.join(ROOT, "tools", "socgen", "socgen.py")
        OUT = os.path.join(ROOT, "build", "socgen_test", "contract_emitter")
        CONFIGS = ["topology"]
        remove_tree(OUT)
        replayed_files = 0
        for name in CONFIGS:
            out = os.path.join(OUT, name)
            config = os.path.join(ROOT, "soc", "configs", f"{name}.yaml")
            (output, status) = run_command(
                sys.executable, GENERATOR, "--config", config, "--out", out
            )
            if status != 0:
                self.fail(f"{name} contract fixture generation failed:\n{stringify(output)}")
            ir = resolved_ir.load(os.path.join(out, "resolved_ir.yaml"))
            emission = contract_emitter.emit(ir)
            if not is_frozen(ir):
                self.fail(f"{name} contract emitter mutated frozen IR")
            expected_files = [
                f"{name}_pkg.sv",
                f"{name}_smoke.sv",
                f"{name}_wiring_contract.sv",
                f"{name}_target_instance_contract.sv",
                f"{name}_control_binding_contract.sv",
            ]
            if emission["file_names"] != expected_files:
                self.fail(f"{name} contract emitter file set mismatch")
            for file in expected_files:
                generated = Path(os.path.join(out, "generated", file)).read_text()
                if generated != emission[file]:
                    self.fail(f"{name} contract saved-IR replay differs for {file}")
                replayed_files = replayed_files + 1
        print(
            f"SOCGEN_CONTRACT_EMITTER_PASS configs={len(CONFIGS)} files={stringify(replayed_files)} saved_ir_replay=1"
        )
