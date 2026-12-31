"""Validate scalar values, identifiers and relative paths shared by compiler inputs."""

import re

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
