"""Validate scalar values, identifiers and relative paths shared by compiler inputs."""

import re
from dataclasses import dataclass

import socgen.lib.diagnostics as diagnostics
from socgen.lib.support import (
    items,
    match_pattern,
    parse_int,
    split_text,
    stringify,
)

SocgenError = diagnostics.Error


def fail_config(message, *, code="SOCGEN-E100", context=None, hint=None):
    raise SocgenError(message, code=code, context=context, hint=hint)


def integer(value, label):
    try:
        if type(value) is int:
            return value
        return parse_int(stringify(value), 0)
    except (ValueError, TypeError):
        return fail_config(f"{label} must be an integer")


def map_value(value, label):
    if not isinstance(value, dict):
        fail_config(f"{label} must be a map")
    return value


def array_value(value, label):
    if not isinstance(value, list):
        fail_config(f"{label} must be an array")
    return value


def name_value(value, label):
    name = stringify(value)
    if not match_pattern(name, re.compile("\\A[a-zA-Z][a-zA-Z0-9_]*\\Z")):
        fail_config(f"{label} must be a non-empty identifier")
    return name


def relative_path(path):
    path = stringify(path)
    if not path or path.startswith("/"):
        fail_config(f"source path must be relative: {path}")
    if ".." in split_text(path, "/"):
        fail_config(f"source path escapes repository: {path}")
    return path


def stringify_keys(value):
    if isinstance(value, dict):
        result = {}
        for key, entry in items(value):
            result[stringify(key)] = stringify_keys(entry)
        return result
    if isinstance(value, list):
        return [stringify_keys(entry) for entry in value]
    return value


@dataclass(frozen=True, kw_only=True)
class Fabric:
    """Parsed bus geometry shared by endpoint, path and region validation."""

    data_width: int
    address_width: int
    local_id_width: int
    target_id_width: int
    clock_domain: str

    @classmethod
    def parse(cls, value):
        fabric = map_value(value, "fabric")
        widths = {
            key: integer(fabric.get(key), f"fabric.{key}")
            for key in ("data_width", "address_width", "local_id_width", "target_id_width")
        }
        if widths["data_width"] not in (32, 64):
            fail_config("fabric.data_width must be 32 or 64")
        if widths["address_width"] != 32:
            fail_config("fabric.address_width must be 32")
        if widths["local_id_width"] <= 0:
            fail_config("fabric.local_id_width must be positive")
        if widths["target_id_width"] < widths["local_id_width"]:
            fail_config("fabric.target_id_width must be >= local_id_width")
        return cls(**widths, clock_domain=stringify(fabric.get("clock_domain", "fabric")))

    def planner_input(self) -> dict:
        return {
            "data_width": self.data_width,
            "local_id_width": self.local_id_width,
            "target_id_width": self.target_id_width,
            "clock_domain": self.clock_domain,
        }

    def validate_target_id(self, backend: str, master_count: int):
        # The fabric prefixes the local AXI ID with the originating master index.
        required = self.local_id_width + (master_count - 1).bit_length()
        if self.target_id_width != required:
            fail_config(
                f"{backend} fabric.target_id_width must be {required} for {master_count} masters"
            )
