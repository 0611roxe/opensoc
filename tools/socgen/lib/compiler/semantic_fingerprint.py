"""Canonicalize the generated contracts and report field-level changes."""

import csv
import json
from pathlib import Path

from socgen.lib.compiler import resolved_ir
from socgen.lib.diagnostics import Error
from socgen.lib.support import content_hash, freeze, read_yaml_file

STRUCTURED_FILES = [
    "allocation_lock.yaml",
    "generated/build_contract.yaml",
    "generated/fabric_budget.yaml",
    "generated/simulation_contract.yaml",
    "generated/soc_address_map.json",
    "generated/soc_clock_reset_map.json",
    "generated/soc_irq_map.json",
    "generated/soc_manifest.json",
    "generated/soc_provider_manifest.json",
]
RAW_PATTERNS = [
    "generated/*.dtsi",
    "generated/*.h",
    "generated/*.ld",
    "generated/*.ldh",
    "generated/*_ocn_cfg.c",
    "generated/socgen_devices.c",
    "generated/socgen_test_registry.c",
    "generated/*_control_binding_contract.sv",
    "generated/*_target_instance_contract.sv",
    "generated/*_target_port_contract.sv",
    "generated/*_wiring_contract.sv",
]
JSON_PATTERNS = ["generated/*_connection_report.json", "generated/*_provider_fragments.json"]


def dump(doc):
    return json.dumps(doc, sort_keys=True, ensure_ascii=False, indent=2) + "\n"


def digest(doc):
    if isinstance(doc, dict):
        doc = {k: v for k, v in doc.items() if k != "sha256"}
    return content_hash(json.dumps(doc, sort_keys=True, ensure_ascii=False, separators=(",", ":")))


def capture(archive, repository_root=Path(__file__).resolve().parents[4]):
    path = Path(archive).resolve()
    root = Path(repository_root).resolve()

    def canonical(v):
        if isinstance(v, dict):
            return {str(k): canonical(v[k]) for k in sorted(v, key=str)}
        if isinstance(v, list):
            return [canonical(x) for x in v]
        if isinstance(v, str):
            return v.replace(str(path), "<archive>").replace(str(root), "<repo>")
        return v

    def matches(patterns):
        return {
            f.relative_to(path).as_posix()
            for pattern in patterns
            for f in path.glob(pattern)
            if f.is_file()
        }

    try:
        ir = resolved_ir.load(str(path / "resolved_ir.yaml"))
        structured = {}
        for name in set(STRUCTURED_FILES) | matches(JSON_PATTERNS):
            f = path / name
            structured[name] = (
                None
                if not f.is_file()
                else json.loads(f.read_text())
                if f.suffix == ".json"
                else read_yaml_file(f)
            )
        tables = {}
        for name in matches(["generated/*.csv"]):
            with (path / name).open() as f:
                tables[name] = list(csv.reader(f, strict=True))
        raw = {name: (path / name).read_text() for name in matches(RAW_PATTERNS)}
        doc = canonical(
            dict(
                fingerprint_schema=1,
                config=ir["config"],
                resolved_ir=ir,
                structured_contracts=structured,
                csv_contracts=tables,
                raw_contracts=raw,
                filelists=ir["filelists"],
            )
        )
        doc["sha256"] = digest(doc)
        return freeze(doc)
    except (OSError, ValueError, csv.Error, resolved_ir.Error) as exc:
        raise Error(f"cannot fingerprint generated archive: {exc}", code="SOCGEN-E429") from exc


def compare(left, right, max_differences=32):
    if max_differences <= 0:
        raise ValueError("max_differences must be positive")
    changes = []

    def preview(value):
        s = (
            value
            if isinstance(value, str)
            else json.dumps(value, sort_keys=True, ensure_ascii=False)
        )
        return s if len(s) <= 240 else s[:237] + "..."

    def add(path, kind, a, b):
        changes.append(dict(path=path, kind=kind, left=preview(a), right=preview(b)))

    def walk(path, a, b):
        if len(changes) >= max_differences:
            return
        if isinstance(a, dict) and isinstance(b, dict):
            for key in sorted(a.keys() | b.keys()):
                if len(changes) >= max_differences:
                    return
                child = path + "." + key
                if key not in a or key not in b:
                    add(
                        child,
                        "missing_left" if key not in a else "missing_right",
                        a.get(key),
                        b.get(key),
                    )
                else:
                    walk(child, a[key], b[key])
        elif isinstance(a, list) and isinstance(b, list):
            if len(a) != len(b):
                return add(path, "length", len(a), len(b))
            for i, (v, w) in enumerate(zip(a, b)):
                walk(f"{path}[{i}]", v, w)
        elif type(a) != type(b):
            add(path, "type", type(a).__name__, type(b).__name__)
        elif a != b:
            add(path, "value", a, b)

    a, b = [capture(p) if isinstance(p, (str, Path)) else p for p in (left, right)]
    walk("$", a, b)
    return freeze(
        dict(
            comparison_schema=1,
            equivalent=not changes,
            left_sha256=digest(a),
            right_sha256=digest(b),
            differences=changes,
        )
    )


def assert_equivalent(left, right):
    result = compare(left, right)
    if not result["equivalent"]:
        first = result["differences"][0]
        raise Error(
            f"generated semantics differ at {first['path']}: {first['kind']}", code="SOCGEN-E429"
        )
    return result
