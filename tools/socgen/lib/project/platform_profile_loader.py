import os
import re
from pathlib import Path

import socgen.lib.diagnostics as diagnostics
from socgen.lib.support import (
    as_dict,
    basename,
    difference,
    freeze,
    glob_paths,
    grep,
    items,
    lookup,
    match_pattern,
    read_yaml_text,
    sorted_entries,
    split_text,
    stringify,
    unique,
)

SCHEMA_KEYS = ["schema", "kind", "profile_versions", "role_resolutions", "interrupt_routes"]
PROFILE_KEYS = ["schema", "kind", "name", "version", "required_roles", "constraints"]
ROLE_KEYS = ["min", "max", "resolution", "label"]
CONSTRAINT_KEYS = [
    "controller_protocols",
    "console_interrupt_route",
    "require_controller_source_capacity",
    "require_timer_hart_match",
    "require_controller_target_capacity",
]
IDENTIFIER = re.compile("\\A[a-z][a-z0-9_]*\\Z")


def single_profile(root):
    paths = [
        path
        for path in glob_paths(os.path.join(root, "soc/platform_profiles/*.yaml"))
        if basename(path) != "profile_schema.yaml"
    ]
    if not paths:
        fail_profile("no platform is installed, prepare a workspace with soc-workspace", "project")
    if len(paths) != 1:
        fail_profile("select one installed platform with --platform", "project")
    return basename(lookup(paths, 0), ".yaml")


def load(root, name):
    try:
        identifier(name, "platform profile name")
        schema_path = os.path.join(root, "profile_schema.yaml")
        profile_path = os.path.join(root, f"{name}.yaml")
        schema = load_yaml(schema_path, "platform profile schema")
        validate_schema(schema)
        profile = load_yaml(profile_path, f"platform profile {name}")
        validate_profile(profile, schema, profile_path)
        return freeze(
            {
                "schema": profile["schema"],
                "kind": profile["kind"],
                "name": profile["name"],
                "version": profile["version"],
                "required_roles": as_dict(sorted_entries(profile["required_roles"])),
                "constraints": profile["constraints"],
                "source": profile_path,
                "schema_source": schema_path,
                "project_template": profile.get("project_template"),
            }
        )
    except OSError as error:
        return fail_profile(f"platform profile cannot be read: {error}", name)
    except ValueError as error:
        return fail_profile(f"invalid YAML: {error}", name)


def validate_schema(schema):
    mapping(schema, "platform profile schema")
    exact_keys(schema, SCHEMA_KEYS, "platform profile schema")
    if schema.get("schema") != 1:
        fail_profile("unsupported platform profile schema", "profile_schema.yaml")
    if schema.get("kind") != "socgen_platform_profile_schema":
        fail_profile("invalid platform profile schema kind", "profile_schema.yaml")
    positive_integer_array(schema.get("profile_versions"), "profile_versions")
    identifier_array(schema.get("role_resolutions"), "role_resolutions")
    return identifier_array(schema.get("interrupt_routes"), "interrupt_routes")


def validate_profile(profile, schema, path):
    label = f"platform profile {basename(path)}"
    mapping(profile, label)
    exact_keys(profile, PROFILE_KEYS, label, optional=["project_template"])
    if "project_template" in profile:
        template = profile.get("project_template")
        mapping(template, f"{label}.project_template")
        exact_keys(template, ["emitter", "module"], f"{label}.project_template")
        emitter = template.get("emitter")
        if not (
            isinstance(emitter, str)
            and emitter.endswith(".py")
            and (not emitter.startswith("/"))
            and (".." not in split_text(emitter, "/"))
        ):
            fail_profile(
                "project_template.emitter must be a repository-relative Python file", label
            )
        if not (
            isinstance(template.get("module"), str)
            and match_pattern(
                template.get("module"), re.compile("\\A[a-zA-Z_]\\w*(?:\\.[a-zA-Z_]\\w*)*\\Z")
            )
        ):
            fail_profile("project_template.module must be a Python module name", label)
    if profile.get("schema") != 1:
        fail_profile("profile schema must be 1", label)
    if profile.get("kind") != "socgen_platform_profile":
        fail_profile("profile kind must be socgen_platform_profile", label)
    identifier(profile.get("name"), f"{label}.name")
    expected = basename(path, ".yaml")
    if profile.get("name") != expected:
        fail_profile(
            f"profile name {stringify(profile.get('name'))} does not match filename {stringify(expected)}",
            label,
        )
    if profile.get("version") not in schema["profile_versions"]:
        fail_profile("unsupported platform profile version", label)
    mapping(profile.get("required_roles"), f"{label}.required_roles")
    if not profile.get("required_roles"):
        fail_profile("required_roles must not be empty", label)
    for role, contract in items(profile.get("required_roles")):
        identifier(role, f"{label}.required_roles key")
        mapping(contract, f"{label}.required_roles.{stringify(role)}")
        exact_keys(contract, ROLE_KEYS, f"{label}.required_roles.{stringify(role)}")
        min_ = contract.get("min")
        max_ = contract.get("max")
        if not (type(min_) is int and min_ >= 0):
            fail_profile(f"{stringify(role)}.min must be a nonnegative integer", label)
        if not (type(max_) is int and max_ > 0):
            fail_profile(f"{stringify(role)}.max must be a positive integer", label)
        if min_ > max_:
            fail_profile(f"{stringify(role)}.min exceeds max", label)
        if contract.get("resolution") not in schema["role_resolutions"]:
            fail_profile(f"{stringify(role)}.resolution is unsupported", label)
        if not (isinstance(contract.get("label"), str) and bool(contract.get("label"))):
            fail_profile(f"{stringify(role)}.label must be a non-empty string", label)
    constraints = profile.get("constraints")
    mapping(constraints, f"{label}.constraints")
    exact_keys(constraints, CONSTRAINT_KEYS, f"{label}.constraints")
    identifier_array(constraints.get("controller_protocols"), "controller_protocols")
    if constraints.get("console_interrupt_route") not in schema["interrupt_routes"]:
        fail_profile("console interrupt route is unsupported", label)
    for key in grep(CONSTRAINT_KEYS, re.compile("^require_")):
        if not isinstance(lookup(constraints, key), bool):
            fail_profile(f"{key} must be boolean", label)
    return grep(CONSTRAINT_KEYS, re.compile("^require_"))


def load_yaml(path, label):
    value = read_yaml_text(Path(path).read_text())
    if value is None:
        fail_profile(f"{label} is empty", path)
    return value


def exact_keys(value, allowed, label, *, optional=None):
    if optional is None:
        optional = []
    unknown = difference(difference(list(value.keys()), allowed), optional)
    missing = difference(allowed, list(value.keys()))
    if unknown:
        fail_profile(
            f"{label} has unknown fields: {stringify(','.join(map(stringify, unknown)))}", label
        )
    if missing:
        return fail_profile(
            f"{label} is missing fields: {stringify(','.join(map(stringify, missing)))}", label
        )


def mapping(value, label):
    if not isinstance(value, dict):
        return fail_profile(f"{label} must be a map", label)


def identifier(value, label):
    if not (isinstance(value, str) and match_pattern(value, IDENTIFIER)):
        return fail_profile(f"{label} must be a lowercase identifier", label)


def identifier_array(value, label):
    if not (isinstance(value, list) and bool(value) and (len(unique(value)) == len(value))):
        fail_profile(f"{label} must be a non-empty unique array", label)
    for entry in value:
        identifier(entry, label)
    return value


def positive_integer_array(value, label):
    if not (
        isinstance(value, list)
        and bool(value)
        and (len(unique(value)) == len(value))
        and all(type(entry) is int and entry > 0 for entry in value)
    ):
        return fail_profile(f"{label} must be a non-empty unique positive integer array", label)


def fail_profile(message, context):
    raise diagnostics.Error(
        message,
        code="SOCGEN-E422",
        context=context,
        hint="select a registered versioned platform profile and fix its required-role policy",
    )
