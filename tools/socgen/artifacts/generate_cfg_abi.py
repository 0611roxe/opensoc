#!/usr/bin/env python3
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
import argparse

from socgen.lib.contracts.cfg_abi import Error, load


def main():
    root = Path(__file__).resolve().parents[3]
    parser = argparse.ArgumentParser()
    parser.add_argument(
        "--input", type=Path, default=root / "soc/ip/registers/ocn_cfg_registers.yaml"
    )
    parser.add_argument("--output", type=Path, default=root / "rtl/core/ocn_cfg_pkg.sv")
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    try:
        definition = load(str(args.input))
    except Error as e:
        sys.exit(f"SOCGEN_CFG_ABI_ERROR {e}")
    expected = definition.sv_package()
    if args.check:
        if not args.output.is_file() or args.output.read_text() != expected:
            sys.exit(f"SOCGEN_CFG_ABI_ERROR stale generated package: {args.output}")
        print(
            f"SOCGEN_CFG_ABI_CHECK_PASS schema={definition.schema} version=0x{definition.version_value:08x}"
        )
    else:
        args.output.parent.mkdir(parents=True, exist_ok=True)
        args.output.write_text(expected)
        print(f"SOCGEN_CFG_ABI_GENERATE_PASS output={args.output}")


if __name__ == "__main__":
    main()
