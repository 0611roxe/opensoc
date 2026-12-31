import socgen.lib.compiler.resolved_ir as resolved_ir
import socgen.lib.contracts.fragment_contract as fragment_contract
from socgen.lib.support import (
    enumerate_values,
    has_value,
    index_of,
    indexes,
    items,
    lookup,
    stringify,
)


def reject_input(message):
    raise Error(message)


class Error(Exception):
    pass


SCHEMA = 2
MINOR = 0


def build_from_project_resolution(*, resolution, resolved_model, fabric_plan=None):
    project = string_key_copy(resolution)
    model = string_key_copy(resolved_model)
    require_hash(project, "ProjectResolution")
    require_hash(model, "resolved project model")
    authoritative = require_hash(project.get("model"), "ProjectResolution.model")
    if authoritative.get("schema") != 2:
        reject_input("ProjectResolution model must use schema 2")
    if model.get("schema") != 2:
        reject_input("resolved project model must use schema 2")
    if model.get("name") != authoritative.get("name"):
        reject_input("resolved project model name differs from ProjectResolution")
    if model.get("project_resolution") != authoritative.get("project_resolution"):
        reject_input("resolved project allocation differs from ProjectResolution")
    return build(normalized=model, fabric_plan=fabric_plan)


def build(*, normalized, fabric_plan=None):
    try:
        config = string_key_copy(normalized)
        require_hash(config, "normalized configuration")
        if has_value(fabric_plan):
            plan = string_key_copy(fabric_plan)
        else:
            plan = None
        if has_value(plan):
            require_hash(plan, "fabric plan")
        masters = require_array(config.get("masters"), "masters")
        targets = require_hash(config.get("targets"), "targets")
        regions = require_array(config.get("regions"), "regions")
        paths = require_array(config.get("paths"), "paths")
        master_plans = indexed_plan(plan, "masters")
        target_plans = indexed_plan(plan, "targets")
        region_plans = indexed_plan(plan, "regions")
        if has_value(plan):
            path_plans = require_array(plan.get("paths"), "fabric plan paths")
        else:
            path_plans = []
        project_resolution = config.get("project_resolution", {})
        if not project_resolution:
            pipeline = {
                "mode": "resolved_ir_only",
                "allocation_policy": "explicit_order",
                "emitter_input": "resolved_ir",
            }
        else:
            pipeline = {
                "mode": "resolved_ir_only",
                "allocation_policy": project_resolution["address_policy"],
                "emitter_input": "resolved_ir",
            }

        def build_resolved(master, index):
            name = master["name"]
            planned = lookup(master_plans, name)
            if has_value(planned):
                check_index(planned, index, f"master {name}")
            return {
                "name": name,
                "index": index,
                "endpoint": master,
                "plan": planned,
                "normalized_endpoint": planned and normalized_endpoint(planned),
                "adapter_chain": planned["ingress_adapters"] if has_value(planned) else [],
                "performance": config["performance_contract"]["masters"][name],
                "accessible_region_indices": [
                    region_index
                    for region_index in indexes(regions)
                    if name in lookup(regions, region_index)["access"]
                ],
            }

        def build_resolved_2(pair, index):
            (name, target) = pair
            planned = lookup(target_plans, name)
            if has_value(planned):
                check_index(planned, index, f"target {name}")
            return {
                "name": name,
                "index": index,
                "endpoint": target,
                "plan": planned,
                "normalized_endpoint": planned and normalized_endpoint(planned),
                "adapter_chain": planned["target_adapters"] if has_value(planned) else [],
                "performance": config["performance_contract"]["targets"][name],
            }

        def build_resolved_3(region, index):
            planned = lookup(region_plans, region["name"])
            if has_value(planned):
                check_index(planned, index, f"region {region['name']}")
            target_index = index_of(list(targets.keys()), region["target"])
            if not has_value(target_index):
                raise Error(f"region {region['name']} references unknown target {region['target']}")
            return {**region, **{"index": index, "target_index": target_index}}

        def build_resolved_4(path, index):
            planned = lookup(path_plans, index)
            if has_value(planned):
                validate_path(path, planned, index)
            return {
                **path,
                **{
                    "index": index,
                    "master_index": next(
                        (
                            pos
                            for (pos, master) in enumerate(masters)
                            if master["name"] == path["master"]
                        ),
                        None,
                    ),
                    "region_index": next(
                        (
                            pos
                            for (pos, region) in enumerate(regions)
                            if region["name"] == path["region"]
                        ),
                        None,
                    ),
                    "target_index": index_of(list(targets.keys()), path["target"]),
                },
            }

        resolved = {
            "schema": SCHEMA,
            "ir_schema": {"major": SCHEMA, "minor": MINOR},
            "project_schema": project_resolution.get("project_schema", config["schema"]),
            "allocation_schema": project_resolution.get("allocation_schema", 0),
            "catalog_schema": project_resolution.get("catalog_schema", 0),
            "fragment_abi": project_resolution.get("fragment_abi", fragment_contract.ABI),
            "config": config["name"],
            "backend": config["backend"],
            "pipeline": pipeline,
            "fabric": plan["fabric"] if has_value(plan) else config["fabric"],
            "performance": config["performance_contract"],
            "masters": [
                build_resolved(master, index) for (master, index) in enumerate_values(masters)
            ],
            "targets": [
                build_resolved_2((name, target), index)
                for ((name, target), index) in enumerate_values(targets)
            ],
            "regions": [
                build_resolved_3(region, index) for (region, index) in enumerate_values(regions)
            ],
            "paths": [build_resolved_4(path, index) for (path, index) in enumerate_values(paths)],
            "islands": config["islands"],
            "peripherals": config["peripherals"],
            "interrupts": config["interrupts"],
            "clock_domains": config["clock_domains"],
            "providers": config["ip_manifests"],
            "software": config["software"],
            "configuration_abi": config["configuration_abi"],
            "filelists": {},
            "config_schema": config["schema"],
            "features": config["features"],
            "platform": config.get("platform", {}),
            "verification": plan.get("verification", {}) if has_value(plan) else {},
            "source_contract": {
                "config_sources": config["config_sources"],
                "project_resolution": project_resolution,
                "adapter_catalog": config.get("adapter_catalog"),
                "reference_map": config.get("reference_map"),
                "integration_profile_resolution": config.get("integration_profile_resolution", []),
                "master_implementations": config.get("master_implementations", []),
            },
        }
        return resolved_ir.build(resolved)
    except resolved_ir.Error as error:
        raise Error(stringify(error))


def normalized_endpoint(plan):
    return {
        "protocol": plan["normalized_protocol"],
        "data_width": plan["normalized_data_width"],
        "id_width": plan["normalized_id_width"],
        "clock_domain": plan["clock_domain"],
    }


def indexed_plan(plan, field):
    if not has_value(plan):
        return {}

    def build_entry(entries):
        expected = len(require_array(lookup(plan, field), f"fabric plan {field}"))
        if len(entries) != expected:
            raise Error(f"duplicate fabric plan {field} ids")

    def make_indexed_plan(entry):
        key = entry["id"]
        return [key, entry]

    build_entry(
        dict(
            make_indexed_plan(entry)
            for entry in require_array(lookup(plan, field), f"fabric plan {field}")
        )
    )
    return dict(
        make_indexed_plan(entry)
        for entry in require_array(lookup(plan, field), f"fabric plan {field}")
    )


def check_index(plan, expected, label):
    if not has_value(plan):
        raise Error(f"fabric plan is missing {label}")
    actual = plan["index"]
    if actual != expected:
        raise Error(
            f"{label} index mismatch: normalized={stringify(expected)} plan={stringify(actual)}"
        )


def validate_path(path, planned, index):
    pairs = {
        "master": "master_id",
        "region": "region_id",
        "target": "target_id",
        "bridges": "adapter_chain",
        "cdc": "cdc_present",
        "cdc_required": "cdc_required",
    }
    for normalized_key, plan_key in items(pairs):
        if path[normalized_key] == planned[plan_key]:
            continue
        raise Error(f"path {index} {stringify(normalized_key)} differs from fabric plan")
    return pairs


def require_hash(value, label):
    if not isinstance(value, dict):
        raise Error(f"{label} must be a map")
    return value


def require_array(value, label):
    if not isinstance(value, list):
        raise Error(f"{label} must be an array")
    return value


def string_key_copy(value):
    if isinstance(value, dict):
        result = {}
        for key, entry in items(value):
            result[stringify(key)] = string_key_copy(entry)
        return result
    if isinstance(value, list):
        return [string_key_copy(entry) for entry in value]
    return value
