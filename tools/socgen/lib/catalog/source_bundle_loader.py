import os
import re
from pathlib import Path

import socgen.lib.catalog.catalog_implementation as catalog_implementation
import socgen.lib.diagnostics as diagnostics
from socgen.lib.support import (
    absolute_path,
    difference,
    freeze,
    has_value,
    items,
    lookup,
    match_pattern,
    read_yaml_text,
    realpath,
    split_text,
    stringify,
    unique,
)

TOP_KEYS = ["schema", "kind", "bundles"]
BUNDLE_KEYS = ["manifest"]
IDENTIFIER = re.compile("\\A[a-z][a-z0-9_]*\\Z")


def load(path, *, root):
    try:
        document = read_yaml_text(Path(path).read_text())
        if not isinstance(document, dict):
            fail_bundle("source bundle catalog must be a map", path)
        exact_keys(document, TOP_KEYS, path)
        if document.get("schema") != 1:
            fail_bundle("unsupported source bundle schema", path)
        if document.get("kind") != "socgen_source_bundle_catalog":
            fail_bundle("invalid source bundle catalog kind", path)
        bundles = document.get("bundles")
        if not (isinstance(bundles, dict) and bool(bundles)):
            fail_bundle("source bundle catalog must contain bundles", path)

        def parse_normalized(name):
            identifier(name, f"source bundle {name}")
            bundle = bundles[name]
            if not isinstance(bundle, dict):
                fail_bundle(f"source bundle {name} must be a map", path)
            exact_keys(bundle, BUNDLE_KEYS, f"source bundle {name}")
            manifest = bundle.get("manifest")
            if has_value(manifest):
                if not (
                    isinstance(manifest, str)
                    and manifest.endswith(".yaml")
                    and (not manifest.startswith("/"))
                    and (".." not in split_text(manifest, "/"))
                ):
                    fail_bundle(
                        f"source bundle {name} manifest must be a repository-relative YAML path",
                        path,
                    )
                full = absolute_path(manifest, root)
                if not full.startswith(f"{stringify(realpath(root))}{stringify(os.sep)}"):
                    fail_bundle(f"source bundle {name} manifest escapes repository", path)
                if not os.path.isfile(full):
                    fail_bundle(
                        f"source bundle {name} manifest does not exist: {stringify(manifest)}", path
                    )
            return [name, {"manifest": manifest}]

        normalized = dict(parse_normalized(name) for name in sorted(bundles))
        return freeze(
            {
                "schema": document["schema"],
                "kind": document["kind"],
                "source": realpath(path),
                "bundles": normalized,
            }
        )
    except OSError as error:
        return fail_bundle(f"source bundle catalog cannot be read: {error}", path)
    except ValueError as error:
        return fail_bundle(f"invalid source bundle YAML: {error}", path)


def validate_catalog(entries, catalog):
    bundles = catalog["bundles"]
    used = []
    for type_, entry in items(entries):
        implementation = catalog_implementation.contract(entry)
        for name, variant in items(implementation["variants"]):
            bundle_name = variant["source_bundle"]
            used.append(bundle_name)
            if bundle_name not in bundles:
                fail_bundle(
                    f"Catalog {stringify(type_)} variant {name} references unknown source bundle {stringify(bundle_name)}",
                    type_,
                )
    missing = difference(unique(used), list(bundles.keys()))
    if missing:
        fail_bundle(
            f"Catalog references unknown source bundles: {stringify(','.join(map(stringify, missing)))}",
            "Catalog",
        )
    return True


def manifest(catalog, name):
    bundle = lookup(catalog["bundles"], name)
    if not has_value(bundle):
        fail_bundle(f"unknown source bundle {name}", "source bundle selection")
    return bundle["manifest"]


def exact_keys(value, allowed, label):
    unknown = difference(list(value.keys()), allowed)
    missing = difference(allowed, list(value.keys()))
    if unknown:
        fail_bundle(
            f"{label} has unknown fields: {stringify(','.join(map(stringify, unknown)))}", label
        )
    if missing:
        return fail_bundle(
            f"{label} is missing fields: {stringify(','.join(map(stringify, missing)))}", label
        )


def identifier(value, label):
    if not (isinstance(value, str) and match_pattern(value, IDENTIFIER)):
        return fail_bundle(f"{label} must be a lowercase identifier", label)


def fail_bundle(message, context):
    raise diagnostics.Error(
        message,
        code="SOCGEN-E422",
        context=context,
        hint="register a stable source bundle and preserve its manifest compile order",
    )
