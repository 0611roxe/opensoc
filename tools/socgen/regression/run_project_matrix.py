#!/usr/bin/env python3
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
import argparse
import copy
import csv
import os
import re
import shutil
import subprocess

from socgen.lib.diagnostics import Error
from socgen.lib.project import preset_overlay
from socgen.lib.support import file_hash, read_yaml_file, yaml_text

ROOT = Path(__file__).resolve().parents[3]


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("matrix", type=Path)
    parser.add_argument("out", type=Path)
    parser.add_argument("tier", choices=("quick", "merge", "release"), nargs="?", default="quick")
    parser.add_argument("simulator", choices=("verilator", "xsim"), nargs="?", default="verilator")
    args = parser.parse_args()
    out = args.out.resolve()
    if ROOT / "build" not in out.parents:
        sys.exit("matrix output must be below repository build/")
    matrix = read_yaml_file(args.matrix)
    if (
        not isinstance(matrix, dict)
        or set(matrix) != {"cases", "kind", "schema"}
        or type(matrix["schema"]) is not int
        or matrix["schema"] != 1
        or matrix["kind"] != "project_regression_matrix"
        or not isinstance(matrix["cases"], list)
        or not matrix["cases"]
    ):
        sys.exit("invalid project regression matrix")
    for item in matrix["cases"]:
        if not isinstance(item, dict) or not isinstance(item.get("name"), str):
            sys.exit("each matrix case requires a name")
    names = [item["name"] for item in matrix["cases"]]
    if len(set(names)) != len(names) or not all(re.fullmatch("[a-z][a-z0-9_]*", v) for v in names):
        sys.exit("invalid or duplicate case names")
    selected = set(filter(None, os.getenv("SOCGEN_PROJECT_CASES", "").split(","))) or set(names)
    if selected - set(names):
        sys.exit("unknown matrix cases")
    out.mkdir(exist_ok=True, parents=True)
    (out / "PASS").unlink(missing_ok=True)
    if args.matrix.resolve() != out / "matrix.yaml":
        shutil.copyfile(args.matrix, out / "matrix.yaml")
    with (out / "manifest.tsv").open("w") as f:
        writer = csv.writer(f, delimiter="\t", lineterminator="\n")
        writer.writerow("case simulator seed status log_sha256".split())
        for item in matrix["cases"]:
            name = item["name"]
            if name not in selected:
                continue
            if set(item) - {"name", "project", "seeds", "software"}:
                sys.exit("unknown matrix case fields")
            rel = Path(item["project"])
            path = (ROOT / rel).resolve(strict=True)
            if rel.is_absolute() or ".." in rel.parts or ROOT not in path.parents:
                sys.exit("unsafe matrix project")
            project = read_yaml_file(path)
            if project.get("kind") == "socgen_project_overlay":
                project = preset_overlay.expand(str(path), root=str(ROOT))["project"]
            seeds = item["seeds"][args.tier]
            if (
                not isinstance(seeds, list)
                or not seeds
                or len(set(seeds)) != len(seeds)
                or any(type(v) is not int or not 0 <= v <= 0xFFFFFFFF for v in seeds)
            ):
                sys.exit("invalid matrix seeds")
            for seed in seeds:
                case = out / f"{name}_{seed}"
                case.mkdir(exist_ok=True)
                doc = copy.deepcopy(project)
                doc["simulation"]["seed"] = seed
                doc["software"]["stress_seed"] = seed
                if "software" in item:
                    settings = item["software"][args.tier]
                    if not isinstance(settings, dict) or set(settings) - {"stress_iterations"}:
                        sys.exit("invalid matrix software settings")
                    doc["software"].update(settings)
                (case / "project.yaml").write_text(yaml_text(doc))
                log = case / "console.log"
                with log.open("w") as stream:
                    run = subprocess.run(
                        [
                            "bash",
                            ROOT / "tools/socgen/runtime/run_project_boot.sh",
                            args.simulator,
                            case / "project.yaml",
                            case / "run",
                            case / "allocation.lock.yaml",
                        ],
                        stdout=stream,
                        stderr=subprocess.STDOUT,
                    )
                writer.writerow(
                    [
                        name,
                        args.simulator,
                        seed,
                        "FAIL" if run.returncode else "PASS",
                        file_hash(log),
                    ]
                )
                f.flush()
                if run.returncode:
                    sys.exit(f"matrix case failed: {name} seed={seed} log={log}")
    (out / "PASS").write_text("PASS\n")
    print(
        f"SOCGEN_PROJECT_MATRIX_PASS tier={args.tier} simulator={args.simulator} cases={len(selected)} out={out}"
    )


if __name__ == "__main__":
    try:
        main()
    except Error as exc:
        sys.exit(f"SOCGEN_MATRIX_ERROR {exc.formatted()}")
    except (KeyError, ValueError, OSError, TypeError) as exc:
        sys.exit(f"SOCGEN_MATRIX_ERROR {exc}")
