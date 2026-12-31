"""Check the user-facing diagnostics at the CLI and emitter boundaries."""

import sys
import unittest
from pathlib import Path
from unittest.mock import patch

from socgen.lib.compiler import artifact_emission_service, compiler, structural_emission_service
from socgen.lib.diagnostics import Error
from socgen.lib.emitters import fpga_emitter, typed_chain_emitter
from socgen.lib.support import read_yaml_text
from socgen.tests.helpers import run_command, temporary


class Diagnostics(unittest.TestCase):
    def test_input_location_and_code(self):
        with temporary() as tmp:
            path = Path(tmp) / "bad.yaml"
            path.write_text("versions: [2,\n  }\n")
            for args, code in [
                (["--config", str(path), "--check"], "SOCGEN-E101"),
                (["validate", "--project", str(path)], "SOCGEN-E423"),
            ]:
                with self.subTest(args=args):
                    log, status = run_command(sys.executable, "tools/socgen/socgen.py", *args)
                    self.assertNotEqual(status, 0)
                    self.assertEqual(len(log.splitlines()), 1, log)
                    self.assertIn(f"SOCGEN_CONFIG_ERROR {code}", log)
                    self.assertIn("bad.yaml:2:3:", log)

    def test_alias_location(self):
        with self.assertRaisesRegex(ValueError, "demo.yaml:2:7: YAML aliases are not allowed"):
            read_yaml_text("key: &value 1\ncopy: *value\n", source="demo.yaml")

    def test_emitter_preserves_cause_and_diagnostic_context(self):
        for service, emitter, method, code, label, context in [
            (
                artifact_emission_service,
                fpga_emitter,
                "emit",
                "SOCGEN-E810",
                "FPGA platform emission",
                "artifact",
            ),
            (
                structural_emission_service,
                typed_chain_emitter,
                "emit_resolved",
                "SOCGEN-E100",
                None,
                "structural",
            ),
        ]:
            cause = emitter.Error("invalid endpoint")
            with (
                self.subTest(emitter=emitter.__name__),
                patch.object(compiler.EmitStage, "call", side_effect=cause) as call,
            ):
                with self.assertRaises(Error) as caught:
                    service.emit("test", {}, emitter, code, label, method=method)
                call.assert_called_once_with("test", {}, callback=getattr(emitter, method))
                error = caught.exception
                self.assertIs(error.__cause__, cause)
                self.assertEqual(error.code, code)
                self.assertIn("invalid endpoint", str(error))
                self.assertEqual(error.context, f"{context} emission service")
                self.assertTrue(error.hint)
