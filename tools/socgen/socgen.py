#!/usr/bin/env python3
"""Command entry point for both project and component workflows."""

import importlib.util
import subprocess
import sys
from pathlib import Path

if sys.version_info < (3, 10) or importlib.util.find_spec("yaml") is None:
    sys.exit(
        "OpenSoC requires Python 3.10+ and PyYAML. Install requirements.txt in your Python environment."
    )
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from socgen.lib.compiler import generator_application
from socgen.lib.diagnostics import Error


def main(argv):
    try:
        if argv and argv[0].startswith("-") and argv[0] not in ("--help", "-h"):
            generator_application.main(argv)
        else:
            from socgen.lib.cli.project import main as run

            run(argv)
    except Error as e:
        sys.exit(f"SOCGEN_CONFIG_ERROR {e.formatted()}")
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as e:
        sys.exit(f"SOCGEN_CONFIG_ERROR SOCGEN-E424 {e}")


if __name__ == "__main__":
    main(sys.argv[1:])
