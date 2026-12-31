import copy
import os
import sys
import unittest
from pathlib import Path

import socgen.lib.compiler.resolved_ir as resolved_ir
import socgen.lib.emitters.filelist_emitter as filelist_emitter
import socgen.lib.planning.source_closure_planner as source_closure_planner
from socgen.lib.support import absolute_path, items, stringify
from socgen.tests.helpers import remove_tree, run_command


class TestFilelistEmitter(unittest.TestCase):
    def test_contract(self):
        ROOT = absolute_path("../../../..", os.path.dirname(__file__))
        OUT = os.path.join(ROOT, "build", "socgen_test", "filelist_emitter")
        GENERATOR = os.path.join(ROOT, "tools", "socgen", "socgen.py")
        remove_tree(OUT)
        config = os.path.join(ROOT, "soc", "configs", "topology.yaml")
        (output, status) = run_command(sys.executable, GENERATOR, "--config", config, "--out", OUT)
        if status != 0:
            self.fail(f"fixture generation failed:\n{stringify(output)}")
        ir = resolved_ir.load(os.path.join(OUT, "resolved_ir.yaml"))
        outputs = filelist_emitter.emit(ir)
        for name, contents in items(outputs):
            if Path(os.path.join(OUT, name)).read_text() != contents:
                self.fail(f"filelist output differs for {name}")
        vivado = outputs["vivado.f"]
        verilator = outputs["verilator.f"]
        if "+incdir+" in vivado:
            self.fail("Vivado filelist retained Verilator +incdir syntax")
        if "+define+" in vivado:
            self.fail("Vivado filelist retained Verilator +define syntax")

        def mutate_list(list_):
            return all(line.startswith("generated/") for line in list_.splitlines(True))

        if not all(mutate_list(list_) for list_ in [vivado, verilator]):
            self.fail("topology filelists must use generated sources only")
        if source_closure_planner.resolve_vivado_sources(["+define+SOCGEN_UNIT_DEFINE"], OUT) != [
            "-d SOCGEN_UNIT_DEFINE"
        ]:
            self.fail("Vivado define conversion is missing")
        if source_closure_planner.native_entries(["+incdir+generated"]) != ["-i generated"]:
            self.fail("Vivado include conversion is missing")
        bad = copy.deepcopy(ir)
        bad["filelists"] = {"../escape.f": "rtl.sv\n"}
        try:
            filelist_emitter.emit(bad)
            self.fail("unsafe filelist path unexpectedly passed")
        except filelist_emitter.Error:
            pass
        print(
            f"SOCGEN_FILELIST_EMITTER_PASS files={len(outputs)} native_vivado=1 native_verilator=1 negative=1"
        )
