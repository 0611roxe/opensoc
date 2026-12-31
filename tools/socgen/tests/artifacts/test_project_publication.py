import filecmp
import os
import shutil
import sys
import unittest

from socgen.lib.support import (
    absolute_path,
    file_hash,
    glob_paths,
    has_value,
    stringify,
)
from socgen.tests.helpers import make_directory, run_command, temporary


class TestProjectPublication(unittest.TestCase):
    def test_contract(self):
        original = os.environ.get("SOCGEN_PROJECT")
        if not stringify(original):
            print("SOCGEN_PROJECT_PUBLICATION_SKIP reason=no_project_selected")
            self.skipTest("select SOCGEN_PROJECT for publication rollback")
        root = absolute_path("../../../..", os.path.dirname(__file__))
        build = os.path.join(root, "build", "socgen")
        make_directory(build)
        with temporary("publication_", build) as dir:
            input_ = os.path.join(dir, "project.yaml")
            lock = os.path.join(dir, "allocation.yaml")
            out = os.path.join(dir, "generated")
            shutil.copy(absolute_path(original, root), input_)

            def build_generate(stage=None):
                env = {"SOCGEN_ENABLE_TEST_HOOKS": "1", "SOCGEN_ATOMIC_TEST_FAIL_AT": stage}
                (text, status) = run_command(
                    env,
                    sys.executable,
                    "tools/socgen/socgen.py",
                    "generate",
                    "--project",
                    input_,
                    "--lock",
                    lock,
                    "--out",
                    out,
                    "--update-lock",
                    "--replace",
                    chdir=root,
                )
                if has_value(stage):
                    expected = (
                        status != 0 and f"injected atomic generation failure at {stage}" in text
                    )
                else:
                    expected = status == 0
                if not has_value(expected):
                    return self.fail(f"unexpected publication result\n{stringify(text)}")

            generate = build_generate
            generate("before_lock_commit")
            if os.path.exists(lock) or os.path.exists(out):
                self.fail("failed initial publication left a lock or output")
            generate()

            def build_snapshot():
                return {
                    file: file_hash(file)
                    for file in [
                        lock,
                        *[
                            file
                            for file in glob_paths(f"{stringify(out)}/**/*")
                            if os.path.isfile(file)
                        ],
                    ]
                }

            snapshot = build_snapshot
            before = snapshot()
            with open(input_, "a") as file:
                print("\n# publication rollback test", file=file)
            for stage in ["after_backup", "after_publish", "before_lock_commit"]:
                generate(stage)
                if snapshot() != before:
                    self.fail(f"{stage} changed accepted files")
            generate()
            if snapshot()[lock] == before[lock]:
                self.fail("successful publication retained the old allocation")
            if not filecmp.cmp(input_, os.path.join(out, "project.yaml")):
                self.fail("published input is stale")
        print("SOCGEN_PROJECT_PUBLICATION_PASS")
