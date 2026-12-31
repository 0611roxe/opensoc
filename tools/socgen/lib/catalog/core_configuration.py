import copy
import os
import re
from pathlib import Path

import socgen.lib.diagnostics as diagnostics
from socgen.lib.support import (
    absolute_path,
    has_value,
    intersection,
    match_pattern,
    realpath,
    sorted_entries,
    split_text,
    stringify,
    unique,
)

ROOT = absolute_path("../../../..", os.path.dirname(__file__))


def validate(value, *, root=ROOT):
    if value is None:
        return None
    if not (isinstance(value, dict) and sorted(value) == ["emitter", "files", "module"]):
        reject_input("configuration must declare emitter, module and files")
    path = value.get("emitter")
    if not (
        isinstance(path, str)
        and (not os.path.isabs(Path(path)))
        and (".." not in split_text(path, "/"))
        and path.endswith(".py")
        and os.path.isfile(os.path.join(root, path))
        and realpath(os.path.join(root, path)).startswith(f"{stringify(realpath(root))}/")
    ):
        reject_input("configuration emitter must be a repository Python file")
    if not (
        isinstance(value.get("module"), str)
        and match_pattern(
            value.get("module"), re.compile("\\A[a-zA-Z_]\\w*(?:\\.[a-zA-Z_]\\w*)*\\Z")
        )
    ):
        reject_input("configuration module must be a Python module name")
    files = value.get("files")
    if not (
        isinstance(files, list)
        and bool(files)
        and (unique(files) == files)
        and all(
            isinstance(file, str)
            and match_pattern(file, re.compile("\\A[a-zA-Z][a-zA-Z0-9_]*\\.(sv|svh|tsv|yaml)\\Z"))
            for file in files
        )
    ):
        reject_input("configuration files must be unique artifact basenames")
    return copy.deepcopy(value)


def emit(ir):
    implementations = ir["source_contract"].get("master_implementations", [])
    files = {}
    for implementation in implementations:
        contract = validate(implementation.get("configuration"))
        if not has_value(contract):
            continue
        import importlib.util

        path = (Path(ROOT) / contract["emitter"]).resolve(strict=True)
        if not path.is_relative_to(ROOT):
            reject_input("configuration emitter escapes repository")
        spec = importlib.util.spec_from_file_location(contract["module"], path)
        if not spec or not spec.loader:
            reject_input("cannot load configuration emitter")
        emitter = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(emitter)
        try:
            outputs = emitter.emit(ir)
        except Exception as exception:
            reject_input(
                f"{stringify(implementation['provider'])} configuration failed: {exception}"
            )
        if not (
            isinstance(outputs, dict)
            and sorted(outputs) == sorted_entries(contract["files"])
            and all(isinstance(contents, str) for contents in list(outputs.values()))
        ):
            reject_input("configuration output set differs from its manifest")
        if intersection(list(files.keys()), list(outputs.keys())):
            reject_input("configuration emitters produce duplicate artifact names")
        files.update(outputs)
    return files


def reject_input(message):
    raise diagnostics.Error(
        message,
        code="SOCGEN-E530",
        context="core configuration",
        hint="fix the implementation configuration manifest",
    )
