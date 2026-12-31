import os
from pathlib import Path

import socgen.lib.diagnostics as diagnostics
from socgen.lib.support import (
    absolute_path,
    read_yaml_text,
    realpath,
    stringify,
)


def load(path, *, root, stack=None):
    if stack is None:
        stack = []
    try:
        real_path = realpath(path)
        if real_path in stack:
            raise diagnostics.Error(
                f"configuration inheritance cycle: {stringify(' -> '.join(map(stringify, stack + [real_path])))}",
                code="SOCGEN-E102",
                context=real_path,
                hint="remove the cyclic base_config reference",
            )
        raw = read_yaml_text(Path(real_path).read_text())
        if not isinstance(raw, dict):
            raise diagnostics.Error(
                f"configuration {stringify(real_path)} must be a map", code="SOCGEN-E101"
            )
        base_ref = raw.get("base_config")
        if not stringify(base_ref):
            return [raw, [real_path]]
        base_path = absolute_path(stringify(base_ref), os.path.dirname(real_path))
        if not inside_root_ok(base_path, root):
            raise diagnostics.Error(
                f"base_config must stay inside repository: {stringify(base_ref)}",
                code="SOCGEN-E102",
                context=real_path,
            )
        if not os.path.isfile(base_path):
            raise diagnostics.Error(
                f"base_config not found: {stringify(base_path)}",
                code="SOCGEN-E102",
                context=real_path,
            )
        (base_config, base_sources) = load(base_path, root=root, stack=stack + [real_path])
        return [deep_merge(base_config, raw), base_sources + [real_path]]
    except ValueError as error:
        raise diagnostics.Error(
            f"invalid YAML in {path}: {error}",
            code="SOCGEN-E101",
            context=path,
            hint="fix YAML syntax; aliases and custom objects are not allowed",
        )
    except OSError:
        raise diagnostics.Error(
            f"configuration not found: {path}", code="SOCGEN-E101", context=path
        )


def deep_merge(base, override):
    """Merge mappings recursively. Explicit scalar and list values replace the base."""
    result = base.copy()
    for key, value in override.items():
        inherited = base.get(key)
        if isinstance(inherited, dict) and isinstance(value, dict):
            value = deep_merge(inherited, value)
        result[key] = value
    return result


def inside_root_ok(path, root):
    expanded_root = absolute_path(root)
    return path == expanded_root or path.startswith(
        f"{stringify(expanded_root)}{stringify(os.sep)}"
    )
