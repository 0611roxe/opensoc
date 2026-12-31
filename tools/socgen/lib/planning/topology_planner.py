import socgen.lib.planning.capability_planner as capability_planner
from socgen.lib.support import (
    has_value,
    index_of,
    items,
    lookup,
    parse_int,
    stringify,
)


class Error(Exception):
    pass


SUPPORTED_BACKENDS = ["composition", "generic_fabric", "typed_fabric"]


def planned_backend_ok(backend):
    return stringify(backend) in SUPPORTED_BACKENDS


def plan(
    *,
    normalized,
    adapter_catalog,
    runtime_iterations,
    typed_runtime,
    runtime_profile=None,
    adapter_plans: capability_planner.AdapterPlans | None = None,
):
    if runtime_profile is None:
        runtime_profile = {}
    try:
        config = stringify_keys(normalized)
        fabric = require_hash(config.get("fabric"), "fabric")
        masters = require_array(config.get("masters"), "masters")
        targets = require_hash(config.get("targets"), "targets")
        regions = require_array(config.get("regions"), "regions")
        paths = require_array(config.get("paths"), "paths")
        clock_domains = require_hash(config.get("clock_domains"), "clock_domains")
        fabric_width = integer(fabric.get("data_width"), "fabric.data_width")
        address_width = integer(fabric.get("address_width"), "fabric.address_width")
        local_id_width = integer(fabric.get("local_id_width"), "fabric.local_id_width")
        target_id_width = integer(fabric.get("target_id_width"), "fabric.target_id_width")
        fabric_clock_domain = stringify(fabric.get("clock_domain", "fabric"))
        planner_fabric = {
            "data_width": fabric_width,
            "local_id_width": local_id_width,
            "target_id_width": target_id_width,
            "clock_domain": fabric_clock_domain,
        }

        # Standalone callers can supply a normalized document without precomputed paths.
        if adapter_plans is None and adapter_catalog is not None:
            adapter_plans = capability_planner.plan_endpoints(
                adapter_catalog,
                planner_fabric,
                masters={
                    m["name"]: endpoint_for(m, m["name"], "ingress", clock_domains) for m in masters
                },
                targets={
                    n: endpoint_for(t, n, "target", clock_domains) for n, t in targets.items()
                },
                profile=fabric.get("adapter_profile"),
            )

        def build_master_plan(master, index):
            name = stringify(master["name"])
            capability_plan = adapter_plans.masters[name] if adapter_plans else None
            if capability_plan is not None:
                endpoint = capability_plan["endpoint_capabilities"]
                adapters = capability_plan["chain"]
            else:
                endpoint = endpoint_for(master, name, "ingress", clock_domains)
                adapters = legacy_ingress_chain(endpoint, planner_fabric)
            adapters = [adapter for adapter in adapters if adapter != "direct"]
            performance = config["performance_contract"]["masters"][name]
            if has_value(performance["write_sanitizer_enable"]):
                adapters.insert(0, "axi_write_sanitizer")
            register_slices = ["axi_register_slice"] * performance["register_slices"]
            if endpoint["protocol"] == "ahb_lite" and lookup(adapters, 0) == "ahb_lite_to_axi32":
                adapters[1:1] = register_slices
            else:
                adapters.extend(register_slices)
            if not adapters:
                adapters = ["direct"]
            return endpoint_plan(
                name,
                index,
                endpoint,
                fabric_width,
                local_id_width,
                "ingress_adapters",
                adapters,
                capability_plan,
            )

        master_plan = [build_master_plan(master, index) for index, master in enumerate(masters)]

        def build_target_plan(name, target, index):
            capability_plan = adapter_plans.targets[name] if adapter_plans else None
            if capability_plan is not None:
                endpoint = capability_plan["endpoint_capabilities"]
                adapters = capability_plan["chain"]
            else:
                endpoint = endpoint_for(target, name, "target", clock_domains)
                adapters = legacy_target_chain(endpoint, planner_fabric)
            adapters = [adapter for adapter in adapters if adapter != "direct"]
            if fabric.get("diagnostic_bypass_burst_limiter", False) is True:
                adapters = [adapter for adapter in adapters if adapter != "axi_burst_limiter"]
            performance = config["performance_contract"]["targets"][name]
            local_stages = ["axi_register_slice"] * performance["register_slices"]
            if performance["queue_depth"] > 0:
                local_stages.append("axi_transaction_fifo")
            write_stages = ["axi_b_response_slice"] * performance["b_response_slices"]
            if lookup(adapters, 0) == "axi_target_cdc":
                insertion = 1
            else:
                insertion = 0
            adapters[insertion:insertion] = local_stages
            adapters[insertion:insertion] = write_stages
            post_limiter_stages = ["axi_register_slice"] * performance[
                "post_limiter_register_slices"
            ]
            limiter_index = index_of(adapters, "axi_burst_limiter")
            if has_value(limiter_index):
                post_limiter_insertion = limiter_index + 1
            else:
                post_limiter_insertion = insertion
            adapters[post_limiter_insertion:post_limiter_insertion] = post_limiter_stages
            if not adapters:
                adapters = ["direct"]
            return {
                **endpoint_plan(
                    name,
                    index,
                    endpoint,
                    fabric_width,
                    target_id_width,
                    "target_adapters",
                    adapters,
                    capability_plan,
                ),
                **{"cdc": target.get("cdc", False) is True},
            }

        target_plan = [
            build_target_plan(name, target, index)
            for index, (name, target) in enumerate(targets.items())
        ]
        target_indices = {name: index for index, name in enumerate(targets)}
        region_indices = {region["name"]: index for index, region in enumerate(regions)}
        master_indices = {master["name"]: index for index, master in enumerate(masters)}
        region_plan = [
            {
                "id": region["name"],
                "index": index,
                "target_id": region["target"],
                "target_index": target_indices[region["target"]],
                "start": "0x%08x" % (integer(region["start"], f"region {region['name']}.start"),),
                "end": "0x%08x" % (integer(region["end"], f"region {region['name']}.end"),),
                "access": region["access"],
            }
            for index, region in enumerate(regions)
        ]
        planned_paths = [
            {
                "master_id": path["master"],
                "master_index": master_indices[path["master"]],
                "region_id": path["region"],
                "region_index": region_indices[path["region"]],
                "target_id": path["target"],
                "target_index": target_indices[path["target"]],
                "adapter_chain": path["bridges"],
                "cdc_present": path["cdc"],
                "cdc_required": path["cdc_required"],
            }
            for path in paths
        ]
        return {
            "schema": 1,
            "config": config["name"],
            "planner": "capability_graph_v3" if has_value(adapter_catalog) else "normalized_axi",
            "adapter_catalog": config.get("adapter_catalog"),
            "path_planning": config["path_planning"],
            "implementation_status": implementation_status(config["backend"]),
            "limits": {"max_masters": 8, "max_targets": 16, "max_regions": 32},
            "fabric": {
                "protocol": "axi4",
                "address_width": address_width,
                "data_width": fabric_width,
                "local_id_width": local_id_width,
                "target_id_width": target_id_width,
                "clock_domain": fabric_clock_domain,
                "narrow_read_duplicate_lanes": fabric.get("narrow_read_duplicate_lanes", False)
                is True,
            },
            "verification": {
                **{
                    "runtime_iterations": runtime_iterations,
                    "typed_runtime": typed_runtime is True,
                },
                **stringify_keys(runtime_profile),
            },
            "performance": config["performance_contract"],
            "masters": master_plan,
            "targets": target_plan,
            "regions": region_plan,
            "paths": planned_paths,
        }
    except (KeyError, TypeError, ValueError, capability_planner.Error) as error:
        raise Error(str(error)) from error


def endpoint_for(raw, name, direction, clock_domains):
    clock_domain = stringify(raw["clock_domain"])
    domain = clock_domains[clock_domain]
    return {
        "name": stringify(name),
        "direction": direction,
        "protocol": stringify(raw["protocol"]),
        "data_width": integer(raw["data_width"], f"{stringify(direction)} {name}.data_width"),
        "id_width": integer(raw.get("id_width", 0), f"{stringify(direction)} {name}.id_width"),
        "clock_domain": clock_domain,
        "reset_owner": stringify(domain.get("source", "soc")),
        "force_cdc": raw.get("cdc", False) is True,
    }


def endpoint_plan(
    name,
    index,
    endpoint,
    fabric_width,
    normalized_id_width,
    adapter_field,
    adapters,
    capability_plan,
):
    return {
        "id": name,
        "index": index,
        "protocol": endpoint["protocol"],
        "endpoint_data_width": endpoint["data_width"],
        "endpoint_id_width": endpoint["id_width"],
        "clock_domain": endpoint["clock_domain"],
        "normalized_protocol": "axi4",
        "normalized_data_width": fabric_width,
        "normalized_id_width": normalized_id_width,
        adapter_field: adapters,
        "capabilities": capability_plan
        and stringify_keys(capability_plan.get("endpoint_capabilities")),
        "planning_cost": capability_plan and stringify_keys(capability_plan.get("cost")),
        "planning_constraints": capability_plan
        and stringify_keys(capability_plan.get("constraints")),
        "planning_decisions": capability_plan and stringify_keys(capability_plan.get("decisions")),
    }


def legacy_ingress_chain(endpoint, fabric):
    adapters = []
    if endpoint["protocol"] == "ahb_lite":
        adapters.append("ahb_lite_to_axi32")
    if endpoint["data_width"] == 32 and fabric["data_width"] == 64:
        adapters.append("axi_width_upsizer_32_to_64")
    if endpoint["clock_domain"] != fabric["clock_domain"]:
        adapters.append("axi_ingress_cdc")
    if not adapters:
        return ["direct"]
    return adapters


def legacy_target_chain(endpoint, fabric):
    adapters = []
    protocol = endpoint["protocol"]
    if protocol in ["apb3", "apb4"]:
        adapters.append("axi_burst_splitter")
        if fabric["data_width"] == 64:
            adapters.append("axi_width_downsizer_64_to_32")
        adapters.append("axi_to_axi_lite")
        adapters.append(f"axi_lite_to_{protocol}_cdc")
    else:
        if protocol != "axi4" or endpoint["data_width"] < fabric["data_width"]:
            adapters.append("axi_burst_limiter")
        if endpoint["clock_domain"] != fabric["clock_domain"] or endpoint["force_cdc"]:
            adapters.append("axi_target_cdc")
        if endpoint["data_width"] == 32 and fabric["data_width"] == 64:
            adapters.append("axi_width_downsizer_64_to_32")
        if protocol == "ahb_lite":
            adapters.append("axi_to_ahb_lite")
        if protocol == "axi4" and endpoint["id_width"] != fabric["target_id_width"]:
            adapters.append(
                f"axi_id_adapter_{stringify(fabric['target_id_width'])}_to_{endpoint['id_width']}"
            )
    if not adapters:
        return ["direct"]
    return adapters


def implementation_status(backend):
    if backend == "composition":
        return "normalized_fabric_and_boundary_adapters_emitted_with_legacy_fallback"
    if backend == "typed_fabric":
        return "capability_emitted_typed_endpoint_composition"
    return "normalized_fabric_template_emitted_endpoints_normalized_by_contract"


def integer(value, label):
    try:
        if type(value) is int:
            return value
        return parse_int(stringify(value), 0)
    except (ValueError, TypeError):
        raise Error(f"{label} must be an integer")


def require_hash(value, label):
    if not isinstance(value, dict):
        raise Error(f"{label} must be a map")
    return value


def require_array(value, label):
    if not isinstance(value, list):
        raise Error(f"{label} must be an array")
    return value


def stringify_keys(value):
    if isinstance(value, dict):
        result = {}
        for key, entry in items(value):
            result[stringify(key)] = stringify_keys(entry)
        return result
    if isinstance(value, list):
        return [stringify_keys(entry) for entry in value]
    return value
