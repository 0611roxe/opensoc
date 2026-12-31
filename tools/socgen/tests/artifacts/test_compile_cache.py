import json
import subprocess
import unittest
from pathlib import Path

from socgen.lib.artifacts import compile_cache as cache
from socgen.tests.helpers import ROOT, temporary


class CompileCache(unittest.TestCase):
    def test_integrity_and_repair(self):
        with temporary() as tmp:
            root = Path(tmp)
            payload = root / "source"
            (payload / "obj").mkdir(parents=True)
            (payload / "obj/model").write_text("model-v1\n")
            entry = root / "cache/verilator/key"
            meta = {"simulator": "verilator", "threads": 2}
            cache.publish(payload, entry, meta)
            self.assertTrue(cache.verify(entry))
            self.assertEqual(cache.restore(entry, root / "restore"), 0)
            self.assertEqual((root / "restore/obj/model").read_text(), "model-v1\n")
            for target, contents in [
                ("obj/model", "tampered"),
                ("manifest.json", "[]"),
                ("manifest.json", "invalid"),
            ]:
                (entry / target).write_text(contents)
                self.assertFalse(cache.verify(entry))
                self.assertEqual(cache.restore(entry, root / "missing"), 1)
                cache.publish(payload, entry, meta)
                self.assertTrue(cache.verify(entry))
            doc = json.loads((entry / "manifest.json").read_text())
            doc["metadata"]["threads"] = 4
            (entry / "manifest.json").write_text(json.dumps(doc))
            self.assertFalse(cache.verify(entry))
            cache.cleanup(root / "cache", 1)
            self.assertTrue((payload / "obj/model").is_file())

    def test_runtime_lock_contention(self):
        with temporary() as tmp:
            subprocess.run(
                [
                    "bash",
                    Path(__file__).with_name("check_cache_lock.sh"),
                    ROOT / "tools/socgen/runtime/compile_cache.sh",
                    tmp,
                ],
                check=True,
            )
