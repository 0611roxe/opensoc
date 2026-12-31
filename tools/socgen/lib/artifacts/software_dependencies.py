"""Track literal firmware includes and binary inputs used by the compiler and cache."""

import os
import re
from collections import deque
from pathlib import Path
from typing import Iterator, NoReturn

from socgen.lib.diagnostics import Error

GENERATED_HEADERS = [
    "socgen_platform.h",
    "socgen_irqs.h",
    "socgen_devices.h",
    "socgen_info.h",
    "socgen_test_registry.h",
]
TOKENS = re.compile(r""""(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|/\*.*?\*/|//[^\n]*""", re.DOTALL)
INCLUDES = re.compile(r"^[ \t]*#[ \t]*(include_next|include|import)\b[ \t]*([^\n]*)", re.MULTILINE)
ASSEMBLY = re.compile(r"(?:^|;)[ \t]*\.(include|incbin)\b([^\n;]*)", re.MULTILINE)
ASM_PATH = re.compile(r'"([^"\\]+)"\s*((?:,\s*(?:0[xX][0-9a-fA-F]+|[0-9]+)\s*){0,2})(?:#.*)?')


def generated_headers(config: str) -> list[str]:
    return GENERATED_HEADERS + [
        f"{config}.h",
        f"{config}_irq.h",
        f"{config}_ocn_cfg.h",
        f"{config}_memory.ldh",
    ]


def inside(root: Path, path: str | Path, *, allow_root: bool = False) -> Path:
    candidate = Path(os.path.abspath(root / Path(path).expanduser()))
    for resolved in (candidate, candidate.resolve()):
        if not resolved.is_relative_to(root) or (resolved == root and not allow_root):
            fail_dependency(f"software input escapes repository: {path}")
    return candidate


def find_input(root: Path, name: str, directories: list[Path]) -> Path | None:
    for directory in directories:
        candidate = directory / name
        if candidate.is_file():
            return inside(root, candidate)
    return None


def strip_comments(match: re.Match) -> str:
    token = match.group()
    if token.startswith(("//", "/*")):
        return re.sub(r"[^\n]", " ", token)
    return token


def included_files(
    path: Path, root: Path, directories: list[Path], generated: set[str], assembly: bool
) -> Iterator[tuple[Path, bool]]:
    """Yield the included path and whether it is an opaque .incbin payload."""
    source = TOKENS.sub(strip_comments, re.sub(r"\\\r?\n", "", path.read_text()))
    for directive, raw in INCLUDES.findall(source):
        operand = raw.strip()
        match = re.fullmatch(r'(?:"([^"]+)"|<([^>]+)>)', operand)
        if directive != "include" or not match:
            fail_dependency(f"use literal #include paths in {path}: {operand}")
        quoted = match[1] is not None
        name = match[1] or match[2]
        if name in generated and not (quoted and (path.parent / name).is_file()):
            continue
        search = [path.parent, *directories] if quoted else directories
        found = find_input(root, name, search)
        if found is not None:
            yield found, False
        elif quoted:
            fail_dependency(f"included file {name} not found from {path}")
    if not assembly:
        return
    for directive, raw in ASSEMBLY.findall(source):
        operand = raw.strip()
        match = ASM_PATH.fullmatch(operand)
        if not match or (directive == "include" and match[2]):
            fail_dependency(f"use literal .{directive} paths in {path}: {operand}")
        name = match[1]
        found = find_input(root, name, [root, *directories])
        if found is None:
            fail_dependency(f"assembly input {name} not found from {path}")
        yield found, directive == "incbin"


def collect(
    *,
    root: str | Path,
    sources: list[str],
    headers: list[str] | None = None,
    include_dirs: list[str] | None = None,
    generated_headers: list[str] = GENERATED_HEADERS,
) -> list[str]:
    try:
        root = Path(root).resolve(strict=True)
        generated = set(generated_headers)
        directories = []
        for name in include_dirs or []:
            directory = inside(root, name, allow_root=True)
            if not directory.is_dir():
                fail_dependency(f"include directory is missing: {name}")
            directories.append(directory)
        pending = deque(
            (inside(root, source), source.lower().endswith((".s", ".inc")), explicit)
            for paths, explicit in ((sources, False), (headers or [], True))
            for source in paths
        )
        visited: set[tuple[Path, bool]] = set()
        dependencies: set[Path] = set()
        while pending:
            path, assembly, explicit = pending.popleft()
            # A recorded header can be a binary payload reached through the startup file.
            if (explicit and path in dependencies) or (path, assembly) in visited:
                continue
            if not path.is_file():
                fail_dependency(f"software input is missing: {path}")
            visited.add((path, assembly))
            dependencies.add(path)
            for child, binary in included_files(path, root, directories, generated, assembly):
                if binary:
                    dependencies.add(child)
                else:
                    pending.appendleft((child, assembly, False))
        return sorted(path.relative_to(root).as_posix() for path in dependencies)
    except (OSError, UnicodeError) as error:
        fail_dependency(str(error))


def contract_inputs(*, root: str | Path, contract: dict) -> list[str]:
    return collect(
        root=root,
        sources=[contract["startup"], *contract["sources"]],
        headers=contract.get("headers", []),
        include_dirs=contract.get("include_dirs", []),
        generated_headers=contract.get("generated_headers", GENERATED_HEADERS),
    )


def verify_contract(*, root: str | Path, contract: dict) -> None:
    base = Path(root).resolve()
    expected = {
        inside(base, path).relative_to(base).as_posix()
        for path in (contract["startup"], *contract["sources"], *contract.get("headers", []))
    }
    if contract_inputs(root=base, contract=contract) != sorted(expected):
        fail_dependency("software include resolution changed, regenerate the project")


def fail_dependency(message: str) -> NoReturn:
    raise Error(message, code="SOCGEN-E610", context="software dependencies")
