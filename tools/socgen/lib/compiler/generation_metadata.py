"""Record reproducible generator inputs and the files published by one compilation."""

import os
import subprocess
import sys
from pathlib import Path

from socgen.lib.compiler import compiler
from socgen.lib.compiler.config_values import fail_config
from socgen.lib.compiler.input_resolution import ResolvedInputs
from socgen.lib.support import content_hash, file_hash, stringify_keys, yaml_text

ROOT = str(Path(__file__).resolve().parents[4])
COMPONENT_PATTERNS = (
    "tools/socgen/socgen.py",
    "tools/socgen/lib/**/*.py",
    "tools/socgen/artifacts/generate_cfg_abi.py",
    "tools/socgen/artifacts/validate_simulation_contract.py",
    "tools/socgen/artifacts/verify_firmware_elf.py",
    "tools/platforms/**/*.py",
    "soc/software_providers.yaml",
    "tools/socgen/runtime/build_riscv_firmware.sh",
    "sim/tb/socgen/socgen_tb_*.sv",
)


def generator_components(profile: str) -> list[str]:
    if profile not in {"project", "fabric_component"}:
        fail_config(f"unsupported generator profile {profile}", code="SOCGEN-E701")
    root = Path(ROOT)
    return sorted(
        {
            path.relative_to(root).as_posix()
            for pattern in COMPONENT_PATTERNS
            for path in root.glob(pattern)
        }
    )


def _digest(hashes: dict[str, str]) -> str:
    return content_hash("".join(f"{path}\x00{hashes[path]}\n" for path in sorted(hashes)))


def generator_digest(components: list[str]) -> str:
    hashes = {}
    for relative in components:
        path = Path(ROOT, relative)
        if not path.is_file():
            fail_config(f"generator component does not exist: {relative}", code="SOCGEN-E701")
        hashes[relative] = file_hash(path)
    return _digest(hashes)


def yaml_dump(value) -> str:
    return yaml_text(value).removeprefix("---\n")


def _command_version(*command, fallback):
    try:
        result = subprocess.run(
            command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True
        )
    except OSError:
        return fallback
    return (
        result.stdout.splitlines()[0].strip()
        if result.returncode == 0 and result.stdout.strip()
        else fallback
    )


def build_lock(inputs: ResolvedInputs, components: list[str], config_digest: str) -> dict:
    """Use the inventory snapshot for both the aggregate digest and individual sources."""
    spec = inputs.model.input_
    hashes = {path: inputs.source_digests[path] for path in components}
    return {
        "lock_schema": 1,
        "config": spec.config_name,
        "config_path": spec.config_path.removeprefix(f"{ROOT}/"),
        "input_kind": spec.input_kind,
        "config_sha256": config_digest,
        "generator_profile": spec.generator_profile,
        "generator_sha256": _digest(hashes),
        "generator_sources": hashes,
        "git_commit": _command_version("git", "-C", ROOT, "rev-parse", "HEAD", fallback="unknown"),
        "python": sys.version.split()[0],
        "tool_versions": {
            "verilator": _command_version("verilator", "--version", fallback="not_found"),
            "vivado_profile": os.environ.get("VIVADO_VERSION", "not_invoked"),
        },
        "environment": {
            "project_memory_limit_gib": os.environ.get("PROJECT_MEMORY_LIMIT_GIB", "512"),
            "host_memory_limit_gib": os.environ.get("HOST_MEMORY_LIMIT_GIB", "906"),
            "xelab_threads": os.environ.get("SOCGEN_XELAB_THREADS", "2"),
        },
        "sources": dict(inputs.source_digests),
        "integration_profiles": stringify_keys(inputs.integration_profiles),
        "integration_profile_resolution": inputs.config["integration_profile_resolution"],
    }


class OutputFiles:
    """Collect products in memory so a failed emitter leaves the output directory untouched."""

    def __init__(self, directory: Path):
        self.directory = directory
        self._products: dict[str, tuple[str | bytes, int | None]] = {}

    def add(self, name: str, contents, *, mode: int | None = None):
        relative = Path(name)
        if relative.is_absolute() or ".." in relative.parts or not relative.parts:
            fail_config(f"expected a relative output path: {name}")
        name = relative.as_posix()
        if name in {"project.yaml", "allocation_lock.yaml", "lock.yaml"}:
            fail_config(f"reserved output path: {name}")
        if name in self._products:
            fail_config(f"duplicate generated output: {name}")
        self._products[name] = (contents, mode)

    def generated(self, entries):
        for name, contents in entries.items():
            self.add(f"generated/{name}", contents)

    def publish(self) -> dict[str, str]:
        hashes = {}
        for name, (contents, mode) in self._products.items():
            path = self.directory / name
            compiler.PublishStage.write(str(path), contents, mode=mode)
            hashes[name] = file_hash(path)
        return hashes


def replay_script(spec: compiler.ValidatedInput) -> str:
    resolve_arg = " --resolve-profile" if spec.request.resolve_profile else ""
    if spec.input_kind == "project_spec":
        direct_replay = '--project "$archive_dir/project.yaml"'
        if spec.request.allocation_lock:
            direct_replay += ' --allocation-lock "$archive_dir/allocation_lock.yaml"'
    else:
        relative = spec.config_path.removeprefix(f"{ROOT}/")
        direct_replay = f'--config "$repo_root/{relative}"'
    config_name = spec.config_name

    return f'''#!/usr/bin/env bash
set -euo pipefail
archive_dir=$(cd "$(dirname "${{BASH_SOURCE[0]}}")" && pwd)
repo_root="$archive_dir"
while [[ "$repo_root" != / && ! -f "$repo_root/tools/socgen/socgen.py" ]]; do
  repo_root=$(dirname "$repo_root")
done
[[ -f "$repo_root/tools/socgen/socgen.py" ]] || {{ echo "SOCGEN-E424 replay archive is outside a SocGen repository" >&2; exit 1; }}
PYTHON=$(bash "$repo_root/tools/env/python.sh")
export PYTHON
replay_out=${{SOCGEN_REPLAY_OUT:-"$repo_root/build/socgen/{config_name}_replay"}}
if [[ -f "$archive_dir/project.yaml" && -f "$archive_dir/allocation_lock.yaml" && -f "$archive_dir/resolved_config.yaml" ]]; then
  "$PYTHON" "$repo_root/tools/socgen/socgen.py" verify --out "$archive_dir"
fi
exec "$PYTHON" "$repo_root/tools/socgen/socgen.py" {direct_replay} --out "$replay_out"{resolve_arg}
'''
