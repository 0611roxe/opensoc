"""Compiler stage contracts, immutable inputs and transactional publication."""

import ast
import inspect
import os
import time
import unittest
from pathlib import Path
from unittest.mock import patch

from socgen.lib.artifacts import archive_verifier
from socgen.lib.cli.project_publication import archive, publication_lock
from socgen.lib.compiler import compiler, generator_application
from socgen.lib.diagnostics import Error
from socgen.lib.support import read_yaml_text
from socgen.tests.helpers import temporary


class PipelineBoundaries(unittest.TestCase):
    def test_stages(self):
        tree = ast.parse(inspect.getsource(generator_application))
        calls = {ast.unparse(n.func) for n in ast.walk(tree) if isinstance(n, ast.Call)}
        self.assertFalse(calls.intersection({"open", "os.mkdir", "os.makedirs"}))
        self.assertFalse(any(c.endswith((".write_text", ".write_bytes")) for c in calls))
        self.assertTrue(any(c.endswith("PublishStage.write") for c in calls))
        self.assertEqual(
            sum(
                c.endswith("emission_service.call") or c.endswith("EmissionService.call")
                for c in calls
            ),
            2,
        )
        for name in (
            "ResolveStage",
            "PlanStage",
            "IrBuildStage",
            "BindStage",
            "EmitStage",
            "PublishStage",
            "VerifyStage",
            "FabricConfigAdapter",
            "ProjectSpecAdapter",
        ):
            self.assertTrue(hasattr(compiler, name), name)
        for func, args in [
            (compiler.BindStage.call, ({},)),
            (compiler.EmitStage.call, ("bad", {})),
        ]:
            with self.assertRaises(Error) as caught:
                func(*args, callback=lambda x: x)
            self.assertEqual(caught.exception.code, "SOCGEN-E103")
        req = compiler.RequestStage.call(["--config", "test.yaml"], root=generator_application.ROOT)
        with self.assertRaises(AttributeError):
            req.config = "changed"

    def test_exclusive_lock_and_stale_candidates(self):
        with temporary() as path:
            root = Path(path)
            product = root / "product"
            payload = product / "nested/payload.txt"
            compiler.PublishStage.write(str(payload), "content", mode=0o755)
            self.assertEqual(payload.read_text(), "content")
            self.assertEqual(payload.stat().st_mode & 0o777, 0o755)
            stale = root / ".product.staging.1234.decaf"
            fresh = root / ".product.replay.1234.cafe"
            unrelated = root / ".product.staging.bad"
            for p in (stale, fresh, unrelated):
                p.mkdir()
            past = time.time() - 7200
            os.utime(stale, (past, past))
            with patch.dict(
                os.environ,
                SOCGEN_PUBLISH_LOCK_TIMEOUT_MS="20",
                SOCGEN_STALE_PUBLISH_AGE_SECONDS="3600",
            ):
                with publication_lock(product) as (wait, removed):
                    self.assertEqual(removed, [stale.name])
                    self.assertLess(wait, 1000)
                    self.assertTrue(fresh.exists() and unrelated.exists())
                    with self.assertRaisesRegex(Error, "timed out"):
                        with publication_lock(product):
                            self.fail("lock granted twice")
                with publication_lock(product) as (_, removed):
                    self.assertEqual(removed, [])

    def test_archive_tampering(self):
        with temporary() as path:
            root = Path(path)
            (root / "project.yaml").write_text("name: unit\n")
            (root / "lock.yaml").write_text("sources: {}\n")
            archive(
                root,
                {"config": {"name": "unit"}, "allocation_lock": {}},
                False,
                False,
                0,
                [],
                "2026-01-01T00:00:00Z",
            )
            verified = archive_verifier.verify(str(root))
            self.assertEqual(verified["name"], "unit")
            with self.assertRaises(TypeError):
                verified["name"] = "changed"
            (root / "project.yaml").write_text("name: altered\n")
            with self.assertRaisesRegex(Error, "checksum mismatch"):
                archive_verifier.verify(str(root))

    def test_yaml_does_not_construct_objects(self):
        for text in ("x: &v [1]\ny: *v", "!!python/object:builtins.object {}"):
            with self.assertRaises(ValueError):
                read_yaml_text(text)
