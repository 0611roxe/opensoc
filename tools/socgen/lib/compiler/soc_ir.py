import socgen.lib.compiler.resolved_ir as resolved_ir
import socgen.lib.contracts.fragment_contract as fragment_contract


def reject_input(message):
    raise Error(message)


class Error(Exception):
    pass


SCHEMA = 2
MINOR = 0


def build_from_project_resolution(*, resolution, resolved_model, fabric_plan=None):
    project = require_hash(resolution, "ProjectResolution")
    model = require_hash(resolved_model, "resolved project model")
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
    config = require_hash(normalized, "normalized configuration")
    plan = require_hash(fabric_plan, "fabric plan") if fabric_plan is not None else None
    masters = require_array(config.get("masters"), "masters")
    targets = require_hash(config.get("targets"), "targets")
    regions = require_array(config.get("regions"), "regions")
    paths = require_array(config.get("paths"), "paths")
    master_indices = {master["name"]: i for i, master in enumerate(masters)}
    target_indices = {name: i for i, name in enumerate(targets)}
    region_indices = {region["name"]: i for i, region in enumerate(regions)}
    master_plans = indexed_plan(plan, "masters", master_indices)
    target_plans = indexed_plan(plan, "targets", target_indices)
    indexed_plan(plan, "regions", region_indices)
    path_plans = require_array(plan.get("paths"), "fabric plan paths") if plan is not None else []
    if plan is not None and len(path_plans) != len(paths):
        raise Error("fabric plan path count differs from normalized configuration")

    project_resolution = config.get("project_resolution", {})
    pipeline = {
        "mode": "resolved_ir_only",
        "allocation_policy": project_resolution["address_policy"]
        if project_resolution
        else "explicit_order",
        "emitter_input": "resolved_ir",
    }

    def resolve_port(name, index, endpoint, planned, kind):
        chain = "ingress_adapters" if kind == "masters" else "target_adapters"
        record = {
            "name": name,
            "index": index,
            "endpoint": endpoint,
            "plan": planned,
            "normalized_endpoint": normalized_endpoint(planned) if planned is not None else None,
            "adapter_chain": planned[chain] if planned is not None else [],
            "performance": config["performance_contract"][kind][name],
        }
        if kind == "masters":
            record["accessible_region_indices"] = [
                i for i, region in enumerate(regions) if name in region["access"]
            ]
        return record

    def resolve_region(region, index):
        if region["target"] not in target_indices:
            raise Error(f"region {region['name']} references unknown target {region['target']}")
        return {**region, "index": index, "target_index": target_indices[region["target"]]}

    def resolve_path(path, index):
        indices = {
            "master_index": master_indices.get(path["master"]),
            "region_index": region_indices.get(path["region"]),
            "target_index": target_indices.get(path["target"]),
        }
        if plan is not None:
            planned = require_hash(path_plans[index], f"fabric plan path {index}")
            validate_path(path, planned, index)
            for key, value in indices.items():
                if type(planned.get(key)) is not int or planned[key] != value:
                    raise Error(f"path {index} {key} differs from fabric plan")
        return {**path, "index": index, **indices}

    try:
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
            "fabric": plan["fabric"] if plan is not None else config["fabric"],
            "performance": config["performance_contract"],
            "masters": [
                resolve_port(
                    master["name"], index, master, master_plans.get(master["name"]), "masters"
                )
                for index, master in enumerate(masters)
            ],
            "targets": [
                resolve_port(name, index, target, target_plans.get(name), "targets")
                for index, (name, target) in enumerate(targets.items())
            ],
            "regions": [resolve_region(region, index) for index, region in enumerate(regions)],
            "paths": [resolve_path(path, index) for index, path in enumerate(paths)],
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
            "verification": plan.get("verification", {}) if plan is not None else {},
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
        raise Error(str(error)) from error


def normalized_endpoint(plan):
    return {
        "protocol": plan["normalized_protocol"],
        "data_width": plan["normalized_data_width"],
        "id_width": plan["normalized_id_width"],
        "clock_domain": plan["clock_domain"],
    }


def indexed_plan(plan: dict | None, field: str, indices: dict[str, int]) -> dict[str, dict]:
    if plan is None:
        return {}
    entries = require_array(plan.get(field), f"fabric plan {field}")
    result = {}
    for position, raw in enumerate(entries):
        entry = require_hash(raw, f"fabric plan {field}[{position}]")
        name = entry.get("id")
        if not isinstance(name, str) or name not in indices:
            raise Error(f"unknown fabric plan {field} id {name}")
        if name in result:
            raise Error(f"duplicate fabric plan {field} ids")
        index = entry.get("index")
        if type(index) is not int or index != indices[name]:
            raise Error(f"{field} {name} index mismatch: normalized={indices[name]} plan={index}")
        result[name] = entry
    missing = indices.keys() - result.keys()
    if missing:
        raise Error(f"fabric plan is missing {field}: {', '.join(sorted(missing))}")
    return result


def validate_path(path, planned, index):
    pairs = {
        "master": "master_id",
        "region": "region_id",
        "target": "target_id",
        "bridges": "adapter_chain",
        "cdc": "cdc_present",
        "cdc_required": "cdc_required",
    }
    for normalized_key, plan_key in pairs.items():
        if path[normalized_key] == planned.get(plan_key):
            continue
        raise Error(f"path {index} {normalized_key} differs from fabric plan")


def require_hash(value, label):
    if not isinstance(value, dict):
        raise Error(f"{label} must be a map")
    return value


def require_array(value, label):
    if not isinstance(value, list):
        raise Error(f"{label} must be an array")
    return value
