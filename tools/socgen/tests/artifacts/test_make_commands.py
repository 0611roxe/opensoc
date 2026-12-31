import os
import re
import unittest
from pathlib import Path

from socgen.lib.support import (
    absolute_path,
    flatten,
    grep,
    has_value,
    lookup,
    scan,
    stringify,
    unique,
)
from socgen.tests.helpers import make_directory, run_command, temporary


class TestMakeCommands(unittest.TestCase):
    def test_contract(self):
        ROOT = absolute_path("../../../..", os.path.dirname(__file__))
        BUILD = os.path.join(ROOT, "build", "socgen")
        make_directory(BUILD)

        def check_make(*args, failure=None):
            env = dict.fromkeys(
                grep(
                    list(os.environ.keys()),
                    re.compile("\\A(?:SOCGEN_|MAKEFLAGS|MAKEOVERRIDES|MFLAGS)"),
                )
            )
            (text, status) = run_command(env, "make", "--no-print-directory", *args, chdir=ROOT)
            if has_value(failure):
                ok = status != 0 and failure in text
            else:
                ok = status == 0
            if not has_value(ok):
                self.fail(
                    f"Unexpected result for make {stringify(' '.join(map(stringify, args)))}\n{stringify(text)}"
                )
            return text

        with temporary("make_commands_", BUILD) as dir:
            out = os.path.join(dir, "generated")
            work = os.path.join(dir, "sim")
            lock = os.path.join(dir, "allocation.yaml")
            Path(lock).write_text("keep\n")
            options = [
                f"SOCGEN_OUT={stringify(out)}",
                f"SOCGEN_WORK={stringify(work)}",
                f"SOCGEN_ALLOCATION_LOCK={stringify(lock)}",
            ]
            selections = [
                "SOCGEN_CONFIG=soc/configs/topology.yaml",
                "SOCGEN_PROJECT=soc/projects/topology.yaml",
                "SOCGEN_PROJECT=soc/projects/a/topology.yaml",
                "SOCGEN_PROJECT=soc/projects/b/topology.yaml",
                "SOCGEN_PROJECT=soc/projects/b/topology.yml",
            ]
            paths = [check_make(selection, "help") for selection in selections]
            for field in [
                "SOCGEN_OUT",
                "SOCGEN_WORK",
                "SOCGEN_RUN_OUT",
                "SOCGEN_SYNTH_OUT",
                "SOCGEN_ALLOCATION_LOCK",
            ]:
                values_ = [
                    lookup(flatten(scan(text, re.compile(f"{field}=(\\S+)"))), -1) for text in paths
                ]
                if None in values_ or len(unique(values_)) != len(paths):
                    self.fail(f"colliding defaults for {field}")
            check_make(*options, "soc-validate")
            if os.path.exists(out) or os.path.exists(work):
                self.fail("validation wrote artifacts")
            check_make(*options, "soc-build", failure="make soc-generate")
            check_make(*options, *["-j4", "soc-generate", "soc-verify"])
            check_make(*options, "soc-sim", failure="make soc-build")
            if os.path.exists(work):
                self.fail("simulation attempted an implicit build")
            check_make(
                *options,
                "SOCGEN_CONFIG=soc/configs/fabric.yaml",
                "soc-verify",
                failure="Selected YAML",
            )
            check_make(
                *options,
                "SOCGEN_CONFIG=soc/configs/fabric.yaml",
                "soc-clean",
                failure="Selected YAML",
            )
            check_make(*options, "soc-synth", failure="requires SOCGEN_PROJECT")
            for unsafe in [dir, out, "build/workspaces", "build/socgen/cache"]:
                check_make(
                    *options, f"SOCGEN_WORK={stringify(unsafe)}", "soc-clean", failure="Unsafe "
                )
            os.symlink(out, work)
            check_make(*options, "soc-clean", failure="Unsafe work")
            os.unlink(work)
            os.mkdir(work)
            Path(os.path.join(work, "compile.log")).write_text("unrelated data")
            check_make(*options, "soc-clean", failure="unrecognized work")
            if not (
                os.path.isfile(os.path.join(out, "lock.yaml"))
                and os.path.isfile(os.path.join(work, "compile.log"))
            ):
                self.fail("clean partially deleted outputs")
            Path(os.path.join(work, ".socgen-config")).write_text(f"verilator\n{stringify(out)}\n")
            Path(os.path.join(work, "BUILD_PASS")).write_text("stale\n")
            Path(os.path.join(work, "PASS")).write_text("old")
            check_make(*options, "soc-sim", failure="stale simulation build")
            if os.path.exists(os.path.join(work, "PASS")):
                self.fail("failed simulation retained PASS")
            check_make(*options, "SOCGEN_SIMULATOR=xsim", "soc-clean", failure="unrecognized work")
            check_make(*options, "soc-clean")
            check_make(*options, "soc-clean")
            if os.path.exists(out) or os.path.exists(work) or Path(lock).read_text() != "keep\n":
                self.fail("unexpected clean scope")
            reports = os.path.join(dir, "reports")
            project = [
                *options,
                *[
                    f"SOCGEN_PROJECT={stringify(dir)}/example.yaml",
                    f"SOCGEN_RUN_OUT={stringify(dir)}/runs",
                    f"SOCGEN_SYNTH_OUT={stringify(reports)}",
                ],
            ]
            make_directory(os.path.join(work, "firmware"))
            Path(os.path.join(work, "firmware.log")).write_text("")
            check_make(*project, "soc-build", failure="unrecognized work")
            Path(os.path.join(work, ".socgen-project")).write_text(f"verilator\n{stringify(out)}\n")
            os.mkdir(reports)
            Path(os.path.join(reports, "verify.log")).write_text("")
            check_make(*project, "soc-clean", failure="unrecognized reports")
            if not os.path.isdir(work):
                self.fail("refused clean removed work")
        print("SOCGEN_MAKE_COMMANDS_PASS")
