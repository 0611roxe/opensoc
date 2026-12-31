#!/usr/bin/env python3
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import argparse
import csv
import math
import subprocess

from socgen.lib.cli.project_publication import ROOT, verify
from socgen.lib.support import file_hash, read_yaml_file


def require(condition, message):
    if not condition:
        raise ValueError(message)


def receipt(file):
    with file.open() as f:
        rows = list(csv.reader(f, delimiter="\t"))
    require(
        rows
        and rows[0] == ["field", "value"]
        and all(len(row) == 2 and row[0] for row in rows[1:])
        and len(set(row[0] for row in rows[1:])) == len(rows) - 1,
        f"invalid release receipt: {file}",
    )
    return dict(rows[1:])


def check_digest(doc, key, path):
    require(
        path.is_file() and file_hash(path) == doc[key], f"release artifact receipt mismatch: {key}"
    )


def verify_design(root, result):
    design = root / "design"
    verify(design)
    for key, name in (
        ("lock", "lock.yaml"),
        ("allocation_lock", "allocation_lock.yaml"),
        ("simulation_contract", "generated/simulation_contract.yaml"),
    ):
        check_digest(result, key + "_sha256", design / name)
    contract = read_yaml_file(design / "generated/simulation_contract.yaml")
    sim = root / "verification/verilator"
    build = receipt(sim / "build_result.tsv")
    run = receipt(sim / "result.tsv")
    for marker in ("PASS", "BUILD_PASS"):
        require(
            (sim / marker).read_text().strip() == "PASS",
            f"missing Verilator success marker: {marker}",
        )
    expected = dict(
        status="PASS",
        simulator="verilator",
        simulation_mode=contract["run"]["mode"],
        simulation_contract_sha256=result["simulation_contract_sha256"],
        generated_lock_sha256=result["lock_sha256"],
    )
    for key, value in expected.items():
        require(build[key] == run[key] == value, f"Verilator receipt mismatch: {key}")
    require(
        build["config"] == contract["config"]
        and build["top"] == contract["design"]["simulation_top_module"],
        "Verilator build targets a different design",
    )
    for field in (
        "simulator_version",
        "filelist_sha256",
        "compile_contract_sha256",
        "firmware_elf_sha256",
        "firmware_mem_sha256",
    ):
        require(build[field] == run[field], f"Verilator build/run mismatch: {field}")
    marker = run["marker"]
    require(
        marker.startswith(contract["result"]["pass_marker"] + " ")
        and f"config={contract['config']}" in marker.split()
        and f"seed={run['seed']}" in marker.split()
        and marker in (root / "evidence/logs/verilator_run.log").read_text().splitlines(),
        "Verilator run marker does not match its contract/log",
    )
    firmware = root / "firmware"
    check_digest(run, "firmware_mem_sha256", firmware / "deploy/firmware.mem")
    if contract["run"]["mode"] == "external_axi":
        require(
            run["firmware_elf_sha256"] == "none",
            "external AXI release unexpectedly declares firmware ELF",
        )
    else:
        check_digest(run, "firmware_elf_sha256", firmware / "deploy/firmware.elf")
        image = receipt(firmware / "reports/firmware_manifest.tsv")
        project = receipt(firmware / "reports/project_firmware_manifest.tsv")
        require(
            project["status"] == "PASS"
            and project["config"] == contract["config"]
            and image.items() <= project.items(),
            "firmware receipts disagree",
        )
        check_digest(project, "generated_lock_sha256", design / "lock.yaml")
        check_digest(project, "build_contract_sha256", design / "generated/build_contract.yaml")
        for ext in ("elf", "mem", "bin"):
            check_digest(image, ext + "_sha256", firmware / ("deploy/firmware." + ext))
        check_digest(image, "elf_contract_sha256", firmware / "reports/firmware_elf_contract.tsv")
    for name in ("design.f", "synthesis.f", "verilator.f", "vivado.f"):
        if not (design / name).is_file():
            continue
        for line in (design / name).read_text().splitlines():
            path = line.strip().removeprefix("+incdir+").removeprefix("-i ").strip()
            require(not Path(path).is_absolute(), f"absolute path in {name}: {path}")


def verify_vivado(root, result, status):
    vivado = root / "verification/vivado"
    if status == "VERILATOR_PASS":
        require(
            all(
                result[field] == "SKIPPED"
                for field in ("vivado_cdc", "vivado_timing", "vivado_drc")
            )
            and (vivado / "SKIPPED").is_file(),
            "missing Vivado SKIPPED evidence",
        )
        return
    reviewed = status == "PASS"
    wns = float(result["vivado_timing_wns_ns"])
    require(
        result["vivado_drc"] == "PASS"
        and result["vivado_timing"] == "OBSERVED_MET"
        and math.isfinite(wns)
        and wns >= 0,
        "Vivado DRC or observed timing did not pass",
    )
    review = receipt(vivado / "run_result.tsv")
    require(
        result["vivado_cdc"] == ("PASS" if reviewed else "COLLECT_PASS")
        and review["status"] == ("REVIEW_PASS" if reviewed else "COLLECT_PASS")
        and review["review"] == ("PASS" if reviewed else "NOT_REVIEWED"),
        "contradictory Vivado CDC review status",
    )
    subprocess.run(
        ["sha256sum", "--quiet", "-c", vivado / "artifacts.sha256"], cwd=root, check=True
    )
    if reviewed:
        reviewer = ROOT / "tools/socgen/artifacts/validate_cdc_report.py"
        require(
            file_hash(vivado / "reviewer.py") == file_hash(reviewer),
            "CDC reviewer identity does not match the trusted verifier",
        )
        output = subprocess.check_output(
            [sys.executable, reviewer, vivado / "cdc.rpt", vivado / "policy.yaml"]
        )
        require(
            output == (vivado / "review.log").read_bytes(),
            "CDC review log does not match the archived report and policy",
        )


def audit(root, allow_verilator_only):
    evidence = root / "evidence"
    result = receipt(evidence / "result.tsv")
    status = result["status"]
    statuses = {"PASS", "VIVADO_COLLECT_PASS", "VERILATOR_PASS"}
    require(
        status in statuses and (allow_verilator_only or status != "VERILATOR_PASS"),
        f"release status is not accepted: {status}",
    )
    require(
        {s for s in statuses if (evidence / s).is_file()} == {status}
        and result["verilator"] == "PASS",
        "release marker mismatch",
    )
    verify_design(root, result)
    verify_vivado(root, result, status)
    manifest = evidence / "manifests/artifact_manifest.tsv"
    listed = set()
    with manifest.open() as f:
        reader = csv.DictReader(f, delimiter="\t")
        require(
            reader.fieldnames == ["path", "size", "sha256"], "artifact manifest header is invalid"
        )
        for row in reader:
            path = Path(row["path"])
            file = (root / path).resolve(strict=True)
            require(
                not path.is_absolute()
                and ".." not in path.parts
                and root in file.parents
                and file not in listed,
                f"unsafe or duplicate artifact path: {path}",
            )
            require(
                file.stat().st_size == int(row["size"]) and file_hash(file) == row["sha256"],
                f"artifact digest mismatch: {path}",
            )
            listed.add(file)
    require(
        {f.resolve() for f in root.rglob("*") if f.is_file()} == listed | {manifest},
        "release contains unlisted artifacts",
    )
    print(f"SOCGEN_SOC_RELEASE_VERIFY_PASS status={status} artifacts={len(listed)} release={root}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--allow-verilator-only", action="store_true")
    parser.add_argument("release", type=Path)
    args = parser.parse_args()
    try:
        audit(args.release.resolve(), args.allow_verilator_only)
    except (OSError, KeyError, ValueError, subprocess.CalledProcessError) as exc:
        sys.exit(str(exc))
