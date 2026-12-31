import copy
import os
import sys
import unittest
from pathlib import Path

import socgen.lib.compiler.resolved_ir as resolved_ir
import socgen.lib.emitters.integration_emitter as integration_emitter
from socgen.lib.support import absolute_path, stringify
from socgen.tests.helpers import remove_tree, run_command


class TestIntegrationEmitter(unittest.TestCase):
    def test_contract(self):
        ROOT = absolute_path("../../../..", os.path.dirname(__file__))
        OUT = os.path.join(ROOT, "build", "socgen_test", "integration_emitter")
        GENERATOR = os.path.join(ROOT, "tools", "socgen", "socgen.py")
        remove_tree(OUT)
        config = os.path.join(ROOT, "soc", "configs", "topology.yaml")
        (output, status) = run_command(sys.executable, GENERATOR, "--config", config, "--out", OUT)
        if status != 0:
            self.fail(f"fixture generation failed:\n{stringify(output)}")
        ir = resolved_ir.load(os.path.join(OUT, "resolved_ir.yaml"))
        outputs = integration_emitter.emit(ir)
        for role in ["contract_name", "shell_name"]:
            name = outputs[role]
            if Path(os.path.join(OUT, "generated", name)).read_text() != outputs[name]:
                self.fail(f"integration output differs for {name}")
        bad = copy.deepcopy(ir)
        bad["targets"] = [{"name": "a"}, {"name": "b"}]
        bad["providers"] = [
            {
                "target_bindings": [
                    {
                        "target": "a",
                        "protocol": "ahb_lite",
                        "fabric_port": "ahb_targets",
                        "fabric_index": 0,
                        "data_width": 32,
                        "id_width": 0,
                    },
                    {
                        "target": "b",
                        "protocol": "ahb_lite",
                        "fabric_port": "ahb_targets",
                        "fabric_index": 7,
                        "data_width": 32,
                        "id_width": 0,
                    },
                ]
            }
        ]
        try:
            integration_emitter.emit(bad)
            self.fail("sparse provider binding unexpectedly passed")
        except integration_emitter.Error:
            pass
        print(
            f"SOCGEN_INTEGRATION_EMITTER_PASS files=2 ports={len(outputs['port_names'])} negative=1"
        )
