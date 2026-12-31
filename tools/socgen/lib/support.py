"""Shared data, path and serialization utilities for the compiler."""

import copy
import glob
import hashlib
import io
import json
import os
import re
from collections import defaultdict
from pathlib import Path

import yaml


def stringify(value):
    if value is None:
        return ""
    if isinstance(value, bool):
        return "true" if value else "false"
    return str(value)


def stringify_keys(value):
    """Copy YAML/IR trees with canonical string keys and editable containers."""
    if isinstance(value, dict):
        return {stringify(key): stringify_keys(child) for key, child in value.items()}
    if isinstance(value, list):
        return [stringify_keys(child) for child in value]
    return value


def has_value(value):
    """A zero index or an empty mapping is a valid explicit selection."""
    return value is not None and value is not False


def inspect_value(value):
    if value is None:
        return "null"
    if isinstance(value, str):
        return json.dumps(value, ensure_ascii=False)
    return stringify(value)


def parse_int(value, base=10):
    if type(value) is int:
        return value
    if not isinstance(value, str):
        raise ValueError(f"expected integer, got {value!r}")
    return int(value, base)


def as_dict(value):
    if value is None:
        return {}
    if hasattr(value, "to_dict"):
        return value.to_dict()
    return dict(value)


def unique(values):
    out = []
    for value in values:
        if value not in out:
            out.append(value)
    return out


def lookup(container, key):
    if isinstance(container, defaultdict):
        return container[key]
    if isinstance(container, dict):
        return container.get(key)
    if isinstance(container, re.Match):
        return container[key]
    try:
        return container[key]
    except IndexError:
        return None


def required(mapping, key, missing):
    if key in mapping:
        return mapping[key]
    return missing()


def dig(container, *path):
    for part in path:
        if container is None:
            return None
        container = lookup(container, part)
    return container


def difference(lhs, rhs):
    if isinstance(lhs, list):
        return [x for x in lhs if x not in rhs]
    return lhs - rhs


def union(lhs, rhs):
    if isinstance(lhs, list):
        return unique(lhs + rhs)
    return lhs | rhs


def intersection(lhs, rhs):
    if isinstance(lhs, list):
        return unique(x for x in lhs if x in rhs)
    return lhs & rhs


def items(data):
    return data.items() if isinstance(data, dict) else data


def filtered(data, test):
    selected = [(k, v) for k, v in items(data) if test(k, v)]
    return dict(selected) if isinstance(data, dict) else selected


def flat_map_values(groups):
    return [v for group in groups for v in (group if isinstance(group, (list, tuple)) else [group])]


def flatten(data):
    return flat_map_values(flatten(v) if isinstance(v, list) else v for v in data)


def sliding_windows(data, n):
    return (data[i : i + n] for i in range(len(data) - n + 1))


def group_by(data, key):
    out = {}
    for v in data:
        out.setdefault(key(v), []).append(v)
    return out


def subset(data, *keys):
    return {k: data[k] for k in keys if k in data}


def compact(data):
    if isinstance(data, dict):
        return {k: v for k, v in data.items() if v is not None}
    return [v for v in data if v is not None]


def delete(data, key):
    if isinstance(data, dict):
        return data.pop(key, None)
    if key in data:
        data.remove(key)


def index_of(data, val):
    try:
        return data.index(val)
    except ValueError:
        return None


def match_pattern(value, pattern):
    return find_match(value, pattern) is not None


def find_match(value, pattern):
    if isinstance(value, re.Pattern):
        return value.search(pattern)
    return re.search(pattern, value)


def scan(value, pattern):
    return re.findall(pattern, value)


def grep(values, pattern):
    return [v for v in values if match_pattern(v, pattern)]


def replace_text(value, pattern, repl, count=0):
    if isinstance(pattern, str):
        return value.replace(pattern, repl, count or -1)
    return pattern.sub(repl, value, count=count)


def chomp(value):
    return value.removesuffix("\n").removesuffix("\r")


def split_text(value, sep=None, limit=0):
    if isinstance(sep, re.Pattern):
        return sep.split(value, max(0, limit - 1))
    return value.split(sep, limit - 1)


def translate(value, src, dst):
    return value.translate(str.maketrans(src, dst * len(src) if len(dst) == 1 else dst))


def absolute_path(path, base=None):
    return os.path.abspath(os.path.join(base or os.getcwd(), os.path.expanduser(path)))


def realpath(path, base=None):
    return str(Path(base or os.getcwd(), path).resolve(strict=True))


def basename(path, suffix=None):
    base = os.path.basename(path)
    return os.path.splitext(base)[0] if suffix == ".*" else base.removesuffix(suffix or "")


def glob_paths(pattern, base=None):
    return sorted(glob.glob(pattern, root_dir=base, recursive=True))


def content_hash(value):
    return hashlib.sha256(value.encode() if isinstance(value, str) else value).hexdigest()


def file_hash(path):
    return content_hash(Path(path).read_bytes())


def _immutable(*args, **kwargs):
    raise TypeError("compiler model is immutable")


class FrozenMap(dict):
    __setitem__ = __delitem__ = clear = pop = popitem = setdefault = update = __ior__ = _immutable

    def __deepcopy__(self, memo):
        return copy.deepcopy(dict(self), memo)

    def __copy__(self):
        return dict(self)


class FrozenList(list):
    __setitem__ = __delitem__ = append = extend = insert = remove = pop = clear = reverse = sort = (
        __iadd__
    ) = __imul__ = _immutable

    def __deepcopy__(self, memo):
        return copy.deepcopy(list(self), memo)

    def __copy__(self):
        return list(self)


def is_frozen(value):
    if isinstance(value, (FrozenList, FrozenMap)):
        return True
    params = getattr(type(value), "__dataclass_params__", None)
    return params is not None and params.frozen


def freeze(value):
    """Seal nested records after validation. deepcopy creates an editable copy."""
    if is_frozen(value):
        return value
    if isinstance(value, dict):
        return FrozenMap({k: freeze(v) for k, v in value.items()})
    if isinstance(value, list):
        return FrozenList(freeze(x) for x in value)
    return value


class ConfigLoader(yaml.SafeLoader):
    def compose_node(self, parent, index):
        if self.check_event(yaml.AliasEvent):
            raise yaml.composer.ComposerError(
                None, None, "YAML aliases are not allowed", self.peek_event().start_mark
            )
        return super().compose_node(parent, index)


def read_yaml_text(value: str, *, source: str | Path = "<input>"):
    """Keep the input location on the same line as the YAML diagnostic."""
    try:
        return yaml.load(value, Loader=ConfigLoader)
    except yaml.MarkedYAMLError as error:
        mark = error.problem_mark or error.context_mark
        where = str(source)
        if mark is not None:
            where += f":{mark.line + 1}:{mark.column + 1}"
        problem = error.problem or error.context or "invalid YAML"
        raise ValueError(f"{where}: {problem}") from error
    except yaml.YAMLError as error:
        raise ValueError(f"{source}: {error}") from error


def read_yaml_file(path: str | Path):
    return read_yaml_text(Path(path).read_text(), source=path)


def yaml_text(data):
    return yaml.safe_dump(
        copy.deepcopy(data), sort_keys=False, allow_unicode=True, width=10000, explicit_start=True
    )


def compact_json(value):
    return json.dumps(value, ensure_ascii=False, separators=(",", ":"))


def pretty_json(value):
    return json.dumps(value, ensure_ascii=False, indent=2)


def csv_text(rows, sep=","):
    """Quote explicit empty strings while leaving missing cells blank."""
    buf = io.StringIO()
    for row in rows:
        fields = []
        for v in row:
            if v == "":
                fields.append('""')
            elif v is None:
                fields.append("")
            else:
                value = stringify(v)
                if any(c in value for c in (sep, '"', "\n", "\r")):
                    value = '"' + value.replace('"', '""') + '"'
                fields.append(value)
        buf.write(sep.join(fields) + "\n")
    return buf.getvalue()


def sorted_entries(data, **opts):
    return sorted(items(data), **opts)
