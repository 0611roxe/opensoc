import os
import re
from pathlib import Path

import socgen.lib.diagnostics as diagnostics
from socgen.lib.support import (
    absolute_path,
    find_match,
    has_value,
    items,
    lookup,
    match_pattern,
    realpath,
    replace_text,
    scan,
    shift,
    stringify,
    unique,
)

GENERATED_HEADERS = [
    "socgen_platform.h",
    "socgen_irqs.h",
    "socgen_devices.h",
    "socgen_info.h",
    "socgen_test_registry.h",
]


def generated_headers(config):
    return GENERATED_HEADERS + [
        f"{stringify(config)}.h",
        f"{stringify(config)}_irq.h",
        f"{stringify(config)}_ocn_cfg.h",
        f"{stringify(config)}_memory.ldh",
    ]


def collect(*, root, sources, headers=None, include_dirs=None, generated_headers=GENERATED_HEADERS):
    if include_dirs is None:
        include_dirs = []
    if headers is None:
        headers = []
    try:
        root = realpath(root)

        def build_directory(path):
            resolved = inside(root, path, allow_root=True)
            if not os.path.isdir(resolved):
                fail_dependency(f"include directory is missing: {path}")
            return resolved

        directories = [build_directory(path) for path in include_dirs]
        pending = [
            [inside(root, path), match_pattern(path, re.compile("\\.(?:s|inc)\\Z", re.I)), False]
            for path in sources
        ] + [
            [inside(root, path), match_pattern(path, re.compile("\\.(?:s|inc)\\Z", re.I)), True]
            for path in headers
        ]
        visited = {}
        dependencies = {}
        while bool(pending):
            (path, assembly, explicit) = shift(pending)
            if explicit and lookup(dependencies, path):
                continue
            if has_value(lookup(visited, (path, assembly))):
                continue
            if not os.path.isfile(path):
                fail_dependency(f"software input is missing: {path}")
            visited[path, assembly] = True
            dependencies[path] = True
            source = replace_text(Path(path).read_text(), re.compile("\\\\\\r?\\n"), "")

            def build_source(token):
                if token.startswith(("/*", "//")):
                    return replace_text(token, re.compile("[^\\n]"), " ")
                return token

            source = re.sub(
                re.compile("\"(?:\\\\.|[^\"\\\\])*\"|'(?:\\\\.|[^'\\\\])*'|/\\*.*?\\*/|//[^\\n]*"),
                lambda match: build_source(match.group()),
                source,
            )
            for directive, operand in items(
                scan(
                    source,
                    re.compile("^[ \\t]*#[ \\t]*(include_next|include|import)\\b[ \\t]*([^\\n]+)"),
                )
            ):
                match = find_match(operand.strip(), re.compile('\\A(?:"([^"]+)"|<([^>]+)>)\\s*\\Z'))
                if not (directive == "include" and match):
                    fail_dependency(
                        f"use literal #include paths in {path}: {stringify(operand.strip())}"
                    )
                name = lookup(match, 1) or lookup(match, 2)
                if has_value(lookup(match, 1)):
                    search = [os.path.dirname(path), *directories]
                else:
                    search = directories
                local = lookup(match, 1) and os.path.join(os.path.dirname(path), name)
                if name in generated_headers and (not (local and os.path.isfile(local))):
                    continue
                found = next(
                    (
                        candidate
                        for candidate in [
                            absolute_path(name, realpath(directory)) for directory in search
                        ]
                        if os.path.isfile(candidate)
                    ),
                    None,
                )
                if has_value(found):
                    pending.insert(0, [inside(root, found), assembly, False])
                elif has_value(lookup(match, 1)):
                    fail_dependency(f"included file {name} not found from {path}")
            if not has_value(assembly):
                continue
            for directive, operand in items(
                scan(source, re.compile("(?:^|;)[ \\t]*\\.(include|incbin)\\b([^\\n;]*)"))
            ):
                match = find_match(
                    operand.strip(),
                    re.compile(
                        '\\A"([^"\\\\]+)"\\s*((?:,\\s*(?:0[xX][0-9a-fA-F]+|[0-9]+)\\s*){0,2})(?:#.*)?\\Z'
                    ),
                )
                if not (match and (directive == "incbin" or not lookup(match, 2))):
                    fail_dependency(
                        f"use literal .{stringify(directive)} paths in {path}: {stringify(operand.strip())}"
                    )
                name = lookup(match, 1)
                found = next(
                    (
                        candidate
                        for candidate in [
                            absolute_path(name, realpath(directory))
                            for directory in [root, *directories]
                        ]
                        if os.path.isfile(candidate)
                    ),
                    None,
                )
                if not has_value(found):
                    fail_dependency(f"assembly input {name} not found from {path}")
                dependency = inside(root, found)
                if directive == "include":
                    pending.insert(0, [dependency, True, False])
                else:
                    dependencies[dependency] = True
        return sorted(
            [
                stringify(os.path.relpath(Path(path), Path(root)))
                for path in list(dependencies.keys())
            ]
        )
    except OSError as error:
        return fail_dependency(stringify(error))


def contract_inputs(*, root, contract):
    return collect(
        root=root,
        sources=[contract["startup"], *contract["sources"]],
        headers=contract.get("headers", []),
        include_dirs=contract.get("include_dirs", []),
        generated_headers=contract.get("generated_headers", GENERATED_HEADERS),
    )


def verify_contract(*, root, contract):
    expected = sorted(
        unique(
            [
                stringify(os.path.relpath(Path(absolute_path(path, root)), Path(root)))
                for path in [
                    contract["startup"],
                    *contract["sources"],
                    *contract.get("headers", []),
                ]
            ]
        )
    )
    actual = contract_inputs(root=root, contract=contract)
    if actual != expected:
        return fail_dependency("software include resolution changed; regenerate the project")


def inside(root, path, *, allow_root=False):
    expanded = absolute_path(path, root)
    if not (expanded.startswith(f"{root}/") or (allow_root and expanded == root)):
        fail_dependency(f"software input escapes repository: {path}")
    real = realpath(expanded)
    if not (real.startswith(f"{root}/") or (allow_root and real == root)):
        fail_dependency(f"software input escapes repository: {path}")
    return expanded


def fail_dependency(message):
    raise diagnostics.Error(message, code="SOCGEN-E610", context="software dependencies")
