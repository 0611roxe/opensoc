import socgen.lib.diagnostics as diagnostics
from socgen.lib.support import (
    enumerate_values,
    items,
    lookup,
    parse_int,
    sorted_entries,
    stringify,
    unique,
)


def array(entries, *, label, name_key="name"):
    try:
        if not isinstance(entries, list):
            reject_input(f"{label} must be an array")
        names = [stringify(entry[name_key]) for entry in entries]
        if len(unique(names)) != len(names):
            reject_input(f"{label} names must be unique")

        def build_ordered(entry):
            return stringify(entry[name_key])

        ordered = order(entries, label=label, callback=build_ordered)
        return [{**entry, **{"index": index}} for (entry, index) in enumerate_values(ordered)]
    except KeyError:
        return reject_input(f"{label} entry is missing {stringify(name_key)}")


def mapping(entries, *, label):
    if not isinstance(entries, dict):
        reject_input(f"{label} must be a map")
    pairs = [[stringify(name), entry] for (name, entry) in items(entries)]

    def build_ordered_2(pair):
        return lookup(pair, 0)

    def build_ordered_3(pair):
        return lookup(pair, -1).get("index")

    ordered = order(pairs, label=label, index_value=build_ordered_3, callback=build_ordered_2)
    return {
        name: {**entry, **{"index": index}} for ((name, entry), index) in enumerate_values(ordered)
    }


def make_module(entry):
    return entry.get("index")


def order(entries, *, label, index_value=make_module, callback=None):
    indexed = sum(index_value(entry) is not None for entry in entries)
    if indexed == 0:
        return sorted_entries(entries, key=lambda entry: callback(entry).lower())
    if indexed != len(entries):
        reject_input(f"{label} must specify index for every entry or none")
    indices = [parse_index(index_value(entry), label) for entry in entries]
    expected = list(range(0, len(entries)))
    if sorted_entries(indices) != expected:
        reject_input(
            f"{label} indices must be unique and contiguous 0..{stringify(len(entries) - 1)}"
        )
    return sorted_entries(entries, key=lambda entry: parse_index(index_value(entry), label))


def parse_index(value, label):
    try:
        return parse_int(stringify(value), 0)
    except (ValueError, TypeError):
        return reject_input(f"{label} index must be an integer")


def reject_input(message):
    raise diagnostics.Error(message, code="SOCGEN-E410", context="resource allocation")
