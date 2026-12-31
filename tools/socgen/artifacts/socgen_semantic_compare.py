#!/usr/bin/env python3
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
import argparse

from socgen.lib.compiler.semantic_fingerprint import compare, dump
from socgen.lib.diagnostics import Error

if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("left")
    parser.add_argument("right")
    parser.add_argument("--report", type=Path)
    args = parser.parse_args()
    try:
        result = compare(args.left, args.right)
    except Error as e:
        sys.exit(e.formatted())
    if args.report:
        args.report.parent.mkdir(parents=True, exist_ok=True)
        args.report.write_text(dump(result))
    if not result["equivalent"]:
        first = result["differences"][0]
        print(
            f"SOCGEN_SEMANTIC_COMPARE_FAIL path={first['path']} kind={first['kind']}",
            file=sys.stderr,
        )
        sys.exit(2)
    print(f"SOCGEN_SEMANTIC_COMPARE_PASS sha256={result['left_sha256']}")
