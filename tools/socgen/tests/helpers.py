"""Utilities shared by the Python regression suite."""

import csv
import os
import shutil
import subprocess
import tempfile
from contextlib import contextmanager
from pathlib import Path

from socgen.lib.providers.masters.fragment import Fragment as MasterFragment
from socgen.lib.providers.masters.registry import Registry as MasterRegistry
from socgen.lib.providers.targets.fragment import Fragment
from socgen.lib.providers.targets.registry import Registry

ROOT = Path(__file__).resolve().parents[3]


def abort(message):
    raise AssertionError(message)


def remove_tree(path):
    if Path(path).exists():
        shutil.rmtree(path)


def make_directory(path):
    Path(path).mkdir(parents=True, exist_ok=True)


def csv_rows(path):
    with open(path) as f:
        return list(csv.DictReader(f))


@contextmanager
def temporary(prefix="test", directory=None):
    base = Path(directory or ROOT / "build/socgen/tests")
    base.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=prefix, dir=base) as path:
        yield path


def run_command(*args, chdir=ROOT):
    env = os.environ.copy()
    if isinstance(args[0], dict):
        for key, v in args[0].items():
            if v is None:
                env.pop(key, None)
            else:
                env[key] = v
        args = args[1:]
    result = subprocess.run(
        args, cwd=chdir, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True
    )
    return result.stdout, result.returncode


__all__ = [
    "Fragment",
    "MasterFragment",
    "Registry",
    "MasterRegistry",
    "temporary",
    "csv_rows",
    "make_directory",
    "remove_tree",
    "run_command",
]
