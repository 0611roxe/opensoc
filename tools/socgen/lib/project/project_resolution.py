import socgen.lib.diagnostics as diagnostics
from socgen.lib.support import (
    difference,
    dig,
    freeze,
    inspect_value,
    items,
    lookup,
    stringify,
    unique,
)

SCHEMA = 1
REQUIRED = [
    "resolution_schema",
    "project",
    "canonical_project_source",
    "input_project",
    "model",
    "config",
    "allocation_lock",
    "previous_lock",
    "diff",
    "sources",
]


def build(value):
    if not isinstance(value, dict):
        reject_input("project resolution must be a map")
    document = string_key_copy(value)
    missing = [field for field in REQUIRED if field not in document]
    unknown = difference(list(document.keys()), REQUIRED)
    if missing:
        reject_input(
            f"project resolution is missing {stringify(','.join(map(stringify, missing)))}"
        )
    if unknown:
        reject_input(
            f"project resolution has unknown fields {stringify(','.join(map(stringify, unknown)))}"
        )
    if document.get("resolution_schema") != SCHEMA:
        reject_input(
            f"unsupported project resolution schema {inspect_value(document.get('resolution_schema'))}"
        )
    for field in [
        "project",
        "canonical_project_source",
        "input_project",
        "model",
        "config",
        "allocation_lock",
        "previous_lock",
        "diff",
    ]:
        if not isinstance(lookup(document, field), dict):
            reject_input(f"project resolution {field} must be a map")
    if not (
        isinstance(document.get("sources"), list)
        and all(isinstance(entry, str) for entry in document.get("sources"))
        and (len(unique(document.get("sources"))) == len(document.get("sources")))
    ):
        reject_input("project resolution sources must be a unique string array")
    if dig(document, "model", "name") != dig(document, "project", "name"):
        reject_input("project resolution model name differs from project name")
    if dig(document, "config", "name") != dig(document, "model", "name"):
        reject_input("project resolution config name differs from model name")
    if dig(document, "model", "schema") != 2:
        reject_input("project resolution model must use schema 2")
    if dig(document, "config", "schema") != 1:
        reject_input("resolved fabric config must use schema 1")
    if not (
        isinstance(dig(document, "model", "project_resolution"), dict)
        and isinstance(dig(document, "config", "project_resolution"), dict)
    ):
        reject_input("project resolution lacks embedded project provenance")
    if dig(document, "allocation_lock", "allocation_schema") != 1:
        reject_input("project resolution allocation lock schema mismatch")
    return freeze(document)


def string_key_copy(value):
    if isinstance(value, dict):
        return {stringify(key): string_key_copy(child) for (key, child) in items(value)}
    if isinstance(value, list):
        return [string_key_copy(child) for child in value]
    return value


def reject_input(message):
    raise diagnostics.Error(
        message,
        code="SOCGEN-E423",
        context="project resolution contract",
        hint="fix the project resolver before passing its result to the compiler",
    )
