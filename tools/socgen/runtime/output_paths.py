"""Validate output ownership before cleaning, building or simulating."""

import os
import shutil
import sys
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[3]
BUILD = ROOT / "build"


def reject(message):
    sys.exit(f"SOCGEN_CONFIG_ERROR SOCGEN-E424 {message} context=soc-{sys.argv[-1]}")


def overlap(a, b):
    return a.is_relative_to(b) or b.is_relative_to(a)


def linked(path):
    return any(p.is_symlink() for p in (path, *path.parents))


def read(path):
    try:
        return yaml.safe_load(path.read_text())
    except (yaml.YAMLError, OSError) as error:
        reject(f"Cannot read {path}: {error}")


def check_input(manifest, kind, source):
    if not manifest.is_file() or manifest.is_symlink():
        reject(f"Missing {manifest}. Run make soc-generate first.")
    data = read(manifest)
    if (
        not isinstance(data, dict)
        or data.get("input_kind") != kind
        or not isinstance(data.get("config_path"), str)
        or Path(os.path.abspath(ROOT / data["config_path"])) != source
    ):
        reject(f"Selected YAML differs from {manifest}. Check the input and output paths.")


def owned(path, key, kind, source, simulator, generated):
    project = kind == "project_spec"

    def lines(name):
        f = path / name
        return f.read_text().splitlines() if f.is_file() and not f.is_symlink() else []

    if key == "generated":
        check_input(path / "lock.yaml", kind, source)
        return (path / "source_manifest.sha256").is_file() and (
            not project or (path / "project_resolution.yaml").is_file()
        )
    if key == "work":
        return lines(".socgen-project" if project else ".socgen-config") == [
            simulator,
            str(generated),
        ]
    if key == "run":
        if (path / ".socgen-run").exists():
            if lines(".socgen-run") != [str(source), simulator]:
                reject(f"Run directory belongs to another project or simulator: {path}")
            return True
        if f"simulator\t{simulator}" in lines("result.tsv"):
            if (path / "lock.log").is_file():
                return True
            check_input(path / "audit/lock.yaml", kind, source)
            return (path / "audit/layout.tsv").is_file()
    if key == "reports":
        return (
            lines(".socgen-synth") == [str(generated)]
            or (path / "design.absolute.f").is_file()
            and any(
                line.startswith("SOCGEN_CONFIG_VERIFY_PASS ") and line.endswith(f" out={generated}")
                for line in lines("verify.log")
            )
        )
    return False


def main(argv):
    source, lock, generated, work, run, reports = [Path(os.path.abspath(arg)) for arg in argv[:6]]
    kind, simulator, action = argv[6:]
    project = kind == "project_spec"
    paths = dict(generated=generated, work=work)
    if project:
        paths.update(run=run, reports=reports)
    targets = {
        "clean": list(paths),
        "generate": ["generated"],
        "verify": [],
        "sim": ["work"],
        "build": ["work"],
        "synth": ["reports"],
        "run": ["generated", "work"] + (["run"] if project else []),
    }.get(action)
    if targets is None:
        reject(f"unknown output action: {action}")
    if {"work", "run"}.intersection(targets) and simulator not in ("xsim", "verilator"):
        reject("SOCGEN_SIMULATOR must be verilator or xsim")
    protected = [source, lock, BUILD / "workspaces", BUILD / "socgen/locks", BUILD / "socgen/cache"]
    if os.getenv("SOCGEN_CACHE_ROOT"):
        protected.append(Path(os.path.abspath(os.environ["SOCGEN_CACHE_ROOT"])))
    if (
        project
        and action in ("generate", "run")
        and (lock == source or linked(lock) or lock.exists() and not lock.is_file())
    ):
        reject(f"Unsafe allocation lock: {lock}")
    for key in targets:
        path = paths[key]
        reserved = protected + [item for other, item in paths.items() if key != other]
        if BUILD not in path.parents or linked(path) or any(overlap(path, v) for v in reserved):
            reject(f"Unsafe {key} path: {path}. Use a separate directory below build/.")
        if not path.exists():
            continue
        if not path.is_dir():
            reject(f"Expected a directory: {path}")
        if any(path.iterdir()) and not owned(path, key, kind, source, simulator, generated):
            reject(f"Refusing to overwrite unrecognized {key} directory: {path}")
    if action == "clean":
        for path in paths.values():
            if path.exists():
                print(f"Removing {path}")
                shutil.rmtree(path)
        print("SOCGEN_CLEAN_PASS")
        return
    if "work" in targets:
        for name in ("PASS", "result.tsv"):
            (work / name).unlink(missing_ok=True)
    if action == "run" and project:
        (run / "PASS").unlink(missing_ok=True)
    if action == "synth":
        for name in ("run_result.tsv", "result.tsv", "artifacts.sha256", "review.log"):
            (reports / name).unlink(missing_ok=True)
    if action in ("generate", "run"):
        return
    check_input(generated / "lock.yaml", kind, source)
    if project:
        archived = generated / "project.yaml"
        if (
            not source.is_file()
            or not archived.is_file()
            or source.read_bytes() != archived.read_bytes()
        ):
            reject("Project YAML has changed. Check SOCGEN_OUT and run make soc-generate.")
        if lock.is_file():
            allocation = read(lock)
            if not isinstance(allocation, dict) or {
                **allocation,
                "project": "project.yaml",
            } != read(generated / "allocation_lock.yaml"):
                reject(
                    "Allocation lock differs from the generated project. Review the diff and run make soc-generate."
                )
    if action == "sim" and not (work / "BUILD_PASS").is_file():
        reject(f"No completed build in {work}. Run make soc-build first.")
    if action == "synth":
        reports.mkdir(parents=True, exist_ok=True)
        (reports / ".socgen-synth").write_text(f"{generated}\n")


if __name__ == "__main__":
    main(sys.argv[1:])
