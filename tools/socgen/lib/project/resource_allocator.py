"""Assign stable indices to named YAML resources without mutating the input."""

from socgen.lib.diagnostics import Error
from socgen.lib.support import parse_int, stringify


def array(entries: list, *, label: str, name_key: str = "name") -> list[dict]:
    if not isinstance(entries, list):
        reject_input(f"{label} must be an array")
    pairs = []
    for position, entry in enumerate(entries):
        if not isinstance(entry, dict):
            reject_input(f"{label}[{position}] must be a map")
        if name_key not in entry:
            reject_input(f"{label}[{position}] is missing {name_key}")
        pairs.append((stringify(entry[name_key]), entry))
    return list(_allocate(pairs, label).values())


def mapping(entries: dict, *, label: str) -> dict[str, dict]:
    if not isinstance(entries, dict):
        reject_input(f"{label} must be a map")
    pairs = []
    for name, entry in entries.items():
        if not isinstance(entry, dict):
            reject_input(f"{label}.{name} must be a map")
        pairs.append((stringify(name), entry))
    return _allocate(pairs, label)


def _allocate(pairs: list[tuple[str, dict]], label: str) -> dict[str, dict]:
    if len({name for name, _ in pairs}) != len(pairs):
        reject_input(f"{label} names must be unique")
    indices = [entry.get("index") for _, entry in pairs]
    if all(index is None for index in indices):
        ordered = sorted(pairs, key=lambda pair: pair[0].lower())
    else:
        if any(index is None for index in indices):
            reject_input(f"{label} must specify index for every entry or none")
        try:
            parsed = [parse_int(index, 0) for index in indices]
        except (ValueError, TypeError):
            reject_input(f"{label} index must be an integer")
        if sorted(parsed) != list(range(len(pairs))):
            reject_input(f"{label} indices must be unique and contiguous 0..{len(pairs) - 1}")
        ordered = [pair for _, pair in sorted(zip(parsed, pairs, strict=True))]
    return {name: {**entry, "index": index} for index, (name, entry) in enumerate(ordered)}


def reject_input(message: str):
    raise Error(message, code="SOCGEN-E410", context="resource allocation")
