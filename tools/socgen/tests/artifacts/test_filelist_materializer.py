import os
import unittest
from pathlib import Path

import socgen.lib.artifacts.filelist_materializer as filelist_materializer
from socgen.lib.support import chomp, scan
from socgen.tests.helpers import temporary


class TestFilelistMaterializer(unittest.TestCase):
    def test_contract(self):
        with temporary("socgen-filelist-") as dir:
            Path(os.path.join(dir, "unit.sv")).write_text("module unit; endmodule\n")
            os.mkdir(os.path.join(dir, "include"))
            input_ = "+define+FLAG=1\n-d OTHER=2\n+incdir+include\n-i include\nunit.sv\n"
            a = filelist_materializer.materialize(input_, base_dir=dir)
            b = filelist_materializer.materialize(input_, base_dir=dir)
            if a != b:
                self.fail("filelist materializer is not deterministic")
            if [chomp(element) for element in a.splitlines(True)[:2]] != [
                "+define+FLAG=1",
                "-d OTHER=2",
            ]:
                self.fail("filelist define changed")
            if os.path.join(dir, "unit.sv") not in a:
                self.fail("filelist source is not absolute")
            if len(scan(a, os.path.join(dir, "include"))) != 2:
                self.fail("filelist include is not absolute")
            try:
                filelist_materializer.materialize("missing.sv\n", base_dir=dir)
                self.fail("missing filelist source unexpectedly passed")
            except filelist_materializer.Error:
                pass
            try:
                filelist_materializer.materialize("--unknown\n", base_dir=dir)
                self.fail("unknown filelist option unexpectedly passed")
            except filelist_materializer.Error:
                pass
        print("SOCGEN_FILELIST_MATERIALIZER_PASS deterministic=1 paths=3 negatives=2")
