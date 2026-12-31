#!/usr/bin/env python3
"""Review the framework index without staging, committing or contacting a remote."""

import subprocess
import sys
from pathlib import Path, PurePosixPath

ROOT = Path(__file__).resolve().parents[1]
FRAMEWORK_FILES = {
    "soc/catalog/core_schema.yaml",
    "soc/configs/fabric.yaml",
    "soc/configs/project_base.yaml",
    "soc/configs/topology.yaml",
    "soc/ip/cdc_por.yaml",
    "soc/ip/adapters/ocn_adapter_catalog.yaml",
    "soc/ip/dependencies/ocn_pulp_dependencies.yaml",
    "soc/ip/fabric/ocn_generic_fabric_generated.yaml",
    "soc/ip/fabric/ocn_generic_fabric_generated_tb.yaml",
    "soc/ip/registers/ocn_cfg_registers.yaml",
    "soc/platform_profiles/profile_schema.yaml",
    "software/tests/simple_soc/minimal_start.S",
    "software/tests/simple_soc/reference.c",
    "software/tests/simple_soc/reference.ld",
    "software/socgen/include/socgen_driver.h",
    "software/socgen/src/socgen_register.c",
    "software/socgen/src/socgen_memory.c",
    "software/socgen/src/socgen_probe.c",
    "rtl/platform/system/ocn_reset_sync.sv",
    "rtl/platform/providers/ocn_platform_ahb_lite_reg_target.sv",
    "rtl/platform/providers/ocn_platform_apb3_reg_target.sv",
    "rtl/platform/providers/ocn_platform_apb4_reg_target.sv",
    "rtl/third_party/pulp/sources.sha256",
    "rtl/third_party/pulp/upstream.sha256",
    "rtl/README.md",
}
PRIVATE = {".local", ".baseline_snapshot", "out", "build", "__pycache__", ".Xil", "xsim.dir"}


def git(*args, check=True):
    return subprocess.run(["git", *args], cwd=ROOT, check=check, stdout=subprocess.PIPE)


def allowed(path):
    if PRIVATE.intersection(path.parts):
        return False
    if str(path) in {".gitignore", "README.md", "scripts/check_staged.py"}:
        return True
    if path.parts[0] == "docs":
        return path.suffix == ".md"
    rel = str(path)
    if rel in {".gitattributes", "Makefile", "requirements.txt"} or rel in FRAMEWORK_FILES:
        return True
    if rel.startswith("examples/first_ip/"):
        return path.suffix in {".md", ".yaml", ".py", ".sh"}
    if rel.startswith(("rtl/bridges/ocn_", "rtl/core/ocn_")):
        return path.suffix == ".sv"
    if rel.startswith("rtl/third_party/pulp/") and path.parts[3] in {
        "common_cells",
        "pulp_axi",
        "pulp_apb",
    }:
        return path.suffix in {".sv", ".svh"} or path.name == "LICENSE"
    if rel.startswith("sim/tb/"):
        return path.suffix == ".sv"
    if rel.startswith("sim/xsim/"):
        return path.suffix in {".sh", ".tcl"}
    if rel.startswith("tools/env/"):
        return path.suffix == ".sh"
    if rel.startswith("tools/socgen/lib/providers/targets/"):
        return path.name in {"base.py", "fragment.py", "registry.py"}
    if rel.startswith("tools/socgen/"):
        return path.suffix in {".md", ".py", ".sh", ".tcl", ".vlt"} or path.name in {
            "LICENSE.txt",
            "socgen_tools.env.example",
        }
    return False


def main():
    records = git("ls-files", "--stage", "-z").stdout.decode().split("\0")
    files = set()
    for record in filter(None, records):
        meta, name = record.split("\t", 1)
        mode, _, stage = meta.split()
        if mode not in {"100644", "100755"} or stage != "0" or not allowed(PurePosixPath(name)):
            sys.exit(f"Review unexpected path, mode or unresolved conflict in index: {name}")
        files.add(name)
    required = FRAMEWORK_FILES | {
        "requirements.txt",
        "README.md",
        ".gitignore",
        "Makefile",
        "examples/first_ip/run.sh",
        "tools/socgen/socgen.py",
        "tools/socgen/vendor/kconfiglib/LICENSE.txt",
    }
    if required - files:
        sys.exit("Missing from index: " + ", ".join(sorted(required - files)))
    # Report filenames only. An automated scan cannot replace reviewing the diff.
    pattern = r"/(nfs/share/home|home|Users)/[a-zA-Z0-9_.-]+/|-----BEGIN ([A-Z0-9]+ )*PRIVATE KEY-----|https?://[^ /]+:[^ /]+@"
    scan = git("grep", "--cached", "-IlE", pattern, "--", check=False)
    if scan.returncode != 1:
        sys.exit("Inspect private paths or credentials in index:\n" + scan.stdout.decode())
    check = git("diff", "--cached", "--check", check=False)
    if check.returncode:
        sys.exit(check.stdout.decode() or "git diff --cached --check failed")
    print(f"OPEN_SOC_INDEX_PASS files={len(files)}")


if __name__ == "__main__":
    main()
