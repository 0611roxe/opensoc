"""Resolve configuration inheritance and retain the ordered source files."""

from pathlib import Path
from typing import NamedTuple

from socgen.lib.diagnostics import Error
from socgen.lib.support import read_yaml_file


class ConfigDocument(NamedTuple):
    config: dict
    sources: list[str]


def _read(path: Path) -> dict:
    try:
        value = read_yaml_file(path)
    except ValueError as error:
        raise Error(
            f"invalid YAML in {error}",
            code="SOCGEN-E101",
            context=str(path),
            hint="check YAML syntax and remove any aliases or custom tags",
        ) from error
    except OSError as error:
        raise Error(
            f"configuration not found: {path}", code="SOCGEN-E101", context=str(path)
        ) from error
    if not isinstance(value, dict):
        raise Error(f"configuration {path} must be a map", code="SOCGEN-E101")
    return value


def load(path: str | Path, *, root: str | Path) -> ConfigDocument:
    """Follow base_config from child to parent, then apply overrides in reverse."""
    root = Path(root).resolve()
    current = Path(path).resolve()
    documents: dict[Path, dict] = {}
    while True:
        if current in documents:
            chain = " -> ".join(map(str, [*documents, current]))
            raise Error(
                f"configuration inheritance cycle: {chain}",
                code="SOCGEN-E102",
                context=str(current),
                hint="remove the cyclic base_config reference",
            )
        document = _read(current)
        documents[current] = document
        ref = document.get("base_config")
        if ref is None or ref == "":
            break
        if not isinstance(ref, str):
            raise Error("base_config must be a file path", code="SOCGEN-E102", context=str(current))
        base = (current.parent / ref).resolve()
        if not base.is_relative_to(root):
            raise Error(
                f"base_config must stay inside repository: {ref}",
                code="SOCGEN-E102",
                context=str(current),
            )
        if not base.is_file():
            raise Error(f"base_config not found: {base}", code="SOCGEN-E102", context=str(current))
        current = base

    config = {}
    for document in reversed(documents.values()):
        config = deep_merge(config, document)
    return ConfigDocument(config, [str(source) for source in reversed(documents)])


def deep_merge(base: dict, override: dict) -> dict:
    """Merge mappings recursively. Explicit scalar and list values replace the base."""
    result = base.copy()
    for key, value in override.items():
        inherited = base.get(key)
        if isinstance(inherited, dict) and isinstance(value, dict):
            value = deep_merge(inherited, value)
        result[key] = value
    return result
