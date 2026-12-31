import re

import socgen.lib.diagnostics as diagnostics
from socgen.lib.support import match_pattern, stringify

FABRIC_BACKENDS = frozenset({"composition", "generic_fabric", "typed_fabric"})
BACKENDS = FABRIC_BACKENDS | {"topology_only"}


def validate_top_level(config, *, schemas=(1,)):
    if not isinstance(config, dict):
        reject_input("top level must be a map")
    if type(config.get("schema")) is not int or config["schema"] not in schemas:
        reject_input(f"unsupported schema {stringify(config.get('schema'))}")
    name = stringify(config.get("name"))
    if not match_pattern(name, re.compile("\\A[a-zA-Z][a-zA-Z0-9_]*\\Z")):
        reject_input("name must be a non-empty identifier")
    backend = stringify(config.get("backend", "topology_only"))
    if backend not in BACKENDS:
        reject_input(f"unsupported backend {stringify(backend)}")
    for field in ["fabric", "masters", "targets", "regions", "software"]:
        if field not in config:
            reject_input(f"missing required top-level field {field}")
    return {"schema": config["schema"], "name": name, "backend": backend}


def reject_input(message):
    raise diagnostics.Error(message, code="SOCGEN-E110", context="top-level schema")
