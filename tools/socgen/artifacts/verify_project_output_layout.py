#!/usr/bin/env python3
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
import csv

from socgen.lib.support import file_hash, read_yaml_file


def receipt(path):
    with path.open() as f:
        return {r["field"]: r["value"] for r in csv.DictReader(f, delimiter="\t")}


def verify(out, pending=False):
    for name in "rtl software filelists config contracts audit simulation".split():
        if not (out / name).is_dir():
            sys.exit(f"missing output category: {name}")
    if (out / "generated").exists():
        sys.exit("unexpected generated directory in organized output")
    with (out / "audit/layout.tsv").open() as f:
        rows = list(csv.DictReader(f, delimiter="\t"))
    if not rows:
        sys.exit("empty layout manifest")
    for row in rows:
        path = out / row["path"]
        if not path.is_file() or file_hash(path) != row["sha256"]:
            sys.exit(f"layout hash mismatch: {path}")
    for filelist in (out / "filelists").glob("*.f"):
        for line in filelist.read_text().splitlines():
            value = line.strip()
            if not value or value.startswith(("#", "//", "-d ", "+define+")):
                continue
            for prefix in ("+incdir+", "-i ", "-f "):
                value = value.removeprefix(prefix)
            if not (out / value).exists():
                sys.exit(f"filelist source missing: {filelist}: {value}")
    ir = read_yaml_file(out / "config/resolved_ir.yaml")
    for name, value in ir["filelists"].items():
        if (out / "filelists" / name).read_text() != value:
            sys.exit(f"resolved IR filelist differs from published filelist: {name}")
    c = read_yaml_file(out / "contracts/simulation_contract.yaml")
    for p in (c["design"]["simulation_file"], c["firmware"]["build_contract"]):
        if not (out / p).is_file() or not (out / p).resolve().is_relative_to(out):
            sys.exit("simulation contract points outside organized output")
    top = receipt(out / (".result.pending.tsv" if pending else "result.tsv"))
    runner = receipt(out / "simulation/result.tsv")
    mode = c["run"]["mode"]
    if top["marker"] != runner["marker"] or any(
        doc["status"] != "PASS" or doc["simulation_mode"] != mode for doc in (top, runner)
    ):
        sys.exit("invalid simulation receipts")
    files = dict(
        resolved_ir_sha256=out / "config/resolved_ir.yaml",
        design_top_sha256=out / "rtl" / (c["config"] + "_design_top.sv"),
    )
    if mode == "external_axi":
        if top["firmware_sha256"] != "none" or runner["firmware_elf_sha256"] != "none":
            sys.exit("external AXI must not require firmware")
    else:
        files["firmware_sha256"] = out / "simulation/firmware/firmware.elf"
    for key, path in files.items():
        if file_hash(path) != top[key]:
            sys.exit(f"top-level receipt mismatch: {key}")
    print(f"SOCGEN_PROJECT_OUTPUT_LAYOUT_PASS files={len(rows)} config={c['config']}")


if __name__ == "__main__":
    verify(Path(sys.argv[1]).resolve(), "--pending" in sys.argv)
