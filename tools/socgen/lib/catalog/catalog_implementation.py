import socgen.lib.diagnostics as diagnostics
from socgen.lib.support import freeze, has_value, items, lookup, stringify

SCHEMA = 1


def build(entry):
    try:
        canonical = entry["implementation"]
        return freeze(
            {
                "schema": SCHEMA,
                "adapter_contract": deep_copy(canonical["adapter_contract"]),
                "software_adapter": canonical["software_adapter"],
                "default_variant": canonical["default_variant"],
                "variants": deep_copy(canonical["variants"]),
            }
        )
    except KeyError as error:
        return fail_contract(f"Catalog implementation is missing {stringify(error.args[0])}")


def contract(entry):
    value = entry.get("implementation_contract")
    if not (isinstance(value, dict) and value.get("schema") == SCHEMA):
        fail_contract(
            f"Catalog entry {stringify(entry.get('type') or '<unknown>')} lacks canonical implementation contract"
        )
    return value


def select(entry, requested=None):
    value = contract(entry)
    name = requested or value["default_variant"]
    variant = lookup(value["variants"], name)
    if not has_value(variant):
        fail_contract(f"Catalog entry {entry['type']} has unknown implementation variant {name}")
    return freeze({"name": name, **deep_copy(variant)})


def deep_copy(value):
    if isinstance(value, dict):
        return {stringify(key): deep_copy(child) for (key, child) in items(value)}
    if isinstance(value, list):
        return [deep_copy(child) for child in value]
    return value


def fail_contract(message):
    raise diagnostics.Error(
        message,
        code="SOCGEN-E422",
        context="Catalog implementation contract",
        hint="declare one adapter contract, a software adapter and versioned implementation variants",
    )
