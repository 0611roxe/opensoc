#!/usr/bin/env python3
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[3]))
import os

from socgen.lib.artifacts.software_dependencies import contract_inputs
from socgen.lib.diagnostics import Error
from socgen.lib.support import compact_json, content_hash, file_hash, read_yaml_file


def calculate(generated, root, compiler_version, code_model=None):
    code_model = code_model or os.getenv("SOCGEN_FW_CODE_MODEL") or "medany"
    if code_model not in ("medlow", "medany"):
        raise ValueError("SOCGEN_FW_CODE_MODEL must be medlow or medany")
    generated = Path(generated).resolve()
    root = Path(root).resolve()
    contract = read_yaml_file(generated / "generated/build_contract.yaml")
    if contract.get("schema") != 1 or contract.get("project_schema") != 2:
        raise ValueError("invalid schema-2 build contract")
    names = [
        "build_contract.yaml",
        "socgen_platform.h",
        "socgen_irqs.h",
        "socgen_linker.ld",
        *contract.get("generated_sources", []),
        *contract.get("generated_headers", []),
    ]
    if any(Path(n).name != n or n == ".." for n in names):
        raise ValueError("unsafe generated firmware input")
    sources = contract_inputs(root=str(root), contract=contract)
    tools = [
        "runtime/build_project_firmware.sh",
        "runtime/build_riscv_firmware.sh",
        "lib/artifacts/firmware_cache_key.py",
        "lib/artifacts/software_dependencies.py",
        "artifacts/verify_firmware_elf.py",
        "lib/contracts/firmware_elf_contract.py",
        "lib/support.py",
    ]
    files = []
    for label, base, paths in (
        ("generated", generated, ["generated/" + n for n in names]),
        ("root", root, [*sources, *("tools/socgen/" + t for t in tools)]),
    ):
        for p in paths:
            path = (base / p).resolve(strict=True)
            files.append([f"{label}/{path.relative_to(base)}", file_hash(path)])
    return content_hash(
        compact_json(
            dict(
                schema=2,
                compiler_version=compiler_version,
                code_model=code_model,
                contract=contract,
                files=sorted(files),
            )
        )
    )


if __name__ == "__main__":
    try:
        print(calculate(*sys.argv[1:]))
    except Error as error:
        sys.exit(f"SOCGEN_CACHE_ERROR {error.formatted()}")
    except (KeyError, ValueError, OSError) as error:
        sys.exit(f"SOCGEN_CACHE_ERROR {error}")
