"""Inventory build outputs. Deletion needs an explicit category and --apply."""

import argparse
import shutil
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
BUILD = ROOT / "build/socgen"
OBJECTS = {"obj", "verilator_obj", "xsim.dir", ".Xil"}


def category(rel):
    first, *parts = rel.parts
    labels = {"cache": "compile-cache", "project_inputs": "input-archive", "releases": "release"}
    if first in labels:
        return labels[first]
    if first == "runs":
        for name in ("rtl", "software", "filelists", "config", "contracts", "audit"):
            if name in parts:
                return "run-" + name.rstrip("s")
    if "generated" in rel.parts:
        return "generated-rtl"
    if OBJECTS.intersection(rel.parts):
        return "simulation-object"
    if first in ("validation", "flow_validation"):
        return "validation-evidence"
    if rel.name in ("README.md", "cache_cleanup_sentinel"):
        return "metadata"
    return "other"


def main():
    parser = argparse.ArgumentParser()
    for option in ("list", "apply", "empty", "cache", "validation", "run-objects"):
        parser.add_argument("--" + option, action="store_true")
    args = parser.parse_args()
    if not BUILD.is_dir() or BUILD.resolve() != BUILD:
        sys.exit("expected build/socgen directory")
    targets = []
    print("path\ttype\tcategory\tsize_bytes")
    for p in sorted(BUILD.rglob("*")):
        rel = p.relative_to(BUILD)
        print(
            p.relative_to(ROOT),
            "dir" if p.is_dir() else "file",
            category(rel),
            p.stat().st_size if p.is_file() else 0,
            sep="\t",
        )
        if p.is_symlink() or not p.is_dir():
            continue
        objects = (
            args.run_objects
            and rel.parts[0] == "runs"
            or args.validation
            and rel.parts[0] in ("validation", "flow_validation")
        )
        if (
            args.cache
            and rel == Path("cache")
            or objects
            and p.name in OBJECTS
            or args.empty
            and not any(p.iterdir())
        ):
            targets.append(p)
    if args.cache or args.run_objects or args.validation or args.empty:
        print(f"cleanup\t{'apply' if args.apply else 'dry-run'}\ttargets={len(targets)}")
        for p in reversed(targets):
            print("REMOVE", p.relative_to(ROOT), sep="\t")
            if args.apply:
                shutil.rmtree(p)
        if args.apply:
            print("SOCGEN_BUILD_ARTIFACT_CLEAN_PASS")
        else:
            print("dry-run only: add --apply to remove listed targets", file=sys.stderr)


if __name__ == "__main__":
    main()
