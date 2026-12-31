import os
import sys
import unittest
from pathlib import Path

import socgen.lib.compiler.resolved_ir as resolved_ir
import socgen.lib.emitters.integration_artifact_emitter as integration_artifact_emitter
from socgen.lib.support import absolute_path, stringify
from socgen.tests.helpers import remove_tree, run_command


class TestIntegrationArtifactEmitter(unittest.TestCase):
    def test_contract(self):
        ROOT = absolute_path("../../../..", os.path.dirname(__file__))
        GENERATOR = os.path.join(ROOT, "tools", "socgen", "socgen.py")
        OUT = os.path.join(ROOT, "build", "socgen_test", "integration_artifact_emitter")
        CONFIGS = ["topology"]

        def replay(root):
            ir = resolved_ir.load(os.path.join(root, "resolved_ir.yaml"))
            emission = integration_artifact_emitter.emit(ir)
            for file in emission["file_names"]:
                generated = Path(os.path.join(root, "generated", file)).read_text()
                if generated != emission[file]:
                    self.fail(f"integration artifact saved-IR replay differs for {file}")
            return len(emission["file_names"])

        remove_tree(OUT)
        files = 0
        for name in CONFIGS:
            out = os.path.join(OUT, name)
            config = os.path.join(ROOT, "soc", "configs", f"{name}.yaml")
            (output, status) = run_command(
                sys.executable, GENERATOR, "--config", config, "--out", out
            )
            if status != 0:
                self.fail(
                    f"{name} integration artifact fixture generation failed:\n{stringify(output)}"
                )
            files = files + replay(out)
        print(
            f"SOCGEN_INTEGRATION_ARTIFACT_EMITTER_PASS configs={len(CONFIGS)} files={stringify(files)} saved_ir_replay=1"
        )
