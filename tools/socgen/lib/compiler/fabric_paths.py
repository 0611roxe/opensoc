"""Check backend capabilities and build the requested or inferred bus paths."""

import socgen.lib.planning.capability_planner as capability_planner
from socgen.lib.compiler.config_values import (
    Fabric,
    array_value,
    fail_config,
    integer,
    map_value,
    name_value,
)
from socgen.lib.compiler.schema_validator import FABRIC_BACKENDS
from socgen.lib.support import (
    enumerate_values,
    has_value,
    index_of,
    items,
    lookup,
    sorted_entries,
    stringify,
)


def plan_paths(
    adapter_catalog,
    config,
    fabric: Fabric,
    master_names,
    masters,
    region_data,
    target_names,
    targets,
):
    master_by_name = dict(zip(master_names, masters, strict=True))
    region_by_name = {region["name"]: region for region in region_data}
    expected_paths = sorted(
        [master, region["name"]] for region in region_data for master in region["access"]
    )
    path_planning = stringify(config.get("path_planning", "explicit"))
    if path_planning not in ["explicit", "capability"]:
        fail_config(f"unsupported path_planning {stringify(path_planning)}")
    if path_planning == "capability":
        if not has_value(adapter_catalog):
            fail_config("path_planning capability requires adapter_catalog")
        if "bridges" in config:
            fail_config("path_planning capability forbids explicit bridges")
        if "paths" in config:
            fail_config("path_planning capability forbids explicit paths")
        bridge_data = []
        planner_fabric_for_paths = {
            "data_width": fabric.data_width,
            "local_id_width": fabric.local_id_width,
            "target_id_width": fabric.target_id_width,
            "clock_domain": fabric.clock_domain,
        }

        def build_master_chain(master, index):
            endpoint = {
                "name": lookup(master_names, index),
                "direction": "ingress",
                "protocol": stringify(master.get("protocol")),
                "data_width": integer(
                    master.get("data_width"),
                    f"master {master_names[index]}.data_width",
                ),
                "id_width": integer(
                    master.get("id_width"),
                    f"master {master_names[index]}.id_width",
                ),
                "clock_domain": stringify(master.get("clock_domain")),
                "force_cdc": master.get("cdc", False) is True,
            }
            try:
                return [
                    lookup(master_names, index),
                    capability_planner.plan_ingress(
                        adapter_catalog, endpoint, planner_fabric_for_paths
                    ).get("chain"),
                ]
            except capability_planner.Error as error:
                return fail_config(stringify(error))

        master_chains = dict(
            build_master_chain(master, index) for (master, index) in enumerate_values(masters)
        )

        def build_target_chain(name):
            target = targets[name]
            endpoint = {
                "name": name,
                "direction": "target",
                "protocol": stringify(target.get("protocol")),
                "data_width": integer(target.get("data_width"), f"target {name}.data_width"),
                "id_width": integer(target.get("id_width") or 0, f"target {name}.id_width"),
                "clock_domain": stringify(target.get("clock_domain")),
                "force_cdc": target.get("cdc", False) is True,
            }
            try:
                return [
                    name,
                    capability_planner.plan_target(
                        adapter_catalog, endpoint, planner_fabric_for_paths
                    ).get("chain"),
                ]
            except capability_planner.Error as error:
                return fail_config(stringify(error))

        target_chains = dict(build_target_chain(name) for name in target_names)

        def build_path_data(master_name, region_name):
            region = region_by_name[region_name]
            chain = [
                *[entry for entry in master_chains[master_name] if entry != "direct"],
                "normalized_axi_fabric",
                *[entry for entry in target_chains[region.get("target")] if entry != "direct"],
            ]
            cdc_seen = any("cdc" in entry for entry in chain)
            master_domain = stringify(master_by_name[master_name].get("clock_domain"))
            target = targets[region.get("target")]
            cdc_required = (
                master_domain != fabric.clock_domain
                or stringify(target.get("clock_domain")) != fabric.clock_domain
                or master_by_name[master_name].get("cdc", False) is True
                or (target.get("cdc", False) is True)
            )
            if cdc_required and (not has_value(cdc_seen)):
                fail_config(f"auto path {master_name}->{stringify(region_name)} lacks required CDC")
            return {
                "master": master_name,
                "region": region_name,
                "target": region.get("target"),
                "bridges": chain,
                "cdc": cdc_seen,
                "cdc_required": cdc_required,
            }

        path_data = [
            build_path_data(master_name, region_name)
            for (master_name, region_name) in items(expected_paths)
        ]
    else:
        bridges = map_value(config["bridges"], "bridges")
        if not bridges:
            fail_config("at least one bridge is required")

        def build_bridge_data(name, bridge):
            bridge_name = name_value(name, "bridge.name")
            map_value(bridge, f"bridge {stringify(bridge_name)}")
            from_protocol = stringify(bridge.get("from_protocol"))
            to_protocol = stringify(bridge.get("to_protocol"))
            from_width = integer(
                bridge.get("from_width"), f"bridge {stringify(bridge_name)}.from_width"
            )
            to_width = integer(bridge.get("to_width"), f"bridge {stringify(bridge_name)}.to_width")
            if from_protocol not in ["axi4", "ahb_lite"]:
                fail_config(f"bridge {stringify(bridge_name)} has unsupported input protocol")
            if to_protocol not in ["axi4", "apb3", "apb4", "ahb_lite"]:
                fail_config(f"bridge {stringify(bridge_name)} has unsupported output protocol")
            if not (from_width in [32, 64] and to_width in [32, 64]):
                fail_config(f"bridge {stringify(bridge_name)} has invalid width")
            if to_protocol in ["apb3", "apb4", "ahb_lite"] and to_width != 32:
                fail_config(
                    f"bridge {stringify(bridge_name)}: {stringify(to_protocol)} output must be 32-bit"
                )
            return {
                "name": bridge_name,
                "from_protocol": from_protocol,
                "to_protocol": to_protocol,
                "from_width": from_width,
                "to_width": to_width,
                "cdc": bridge.get("cdc", False) is True,
            }

        bridge_data = [build_bridge_data(name, bridge) for (name, bridge) in items(bridges)]
        bridge_by_name = {bridge.get("name"): bridge for bridge in bridge_data}
        paths = array_value(config["paths"], "paths")
        seen_paths = {}

        def parse_explicit_path(path, index):
            map_value(path, f"path[{index}]")
            master_name = name_value(path.get("master"), f"path[{index}].master")
            region_name = name_value(path.get("region"), f"path[{index}].region")
            if master_name not in master_by_name:
                fail_config(f"path refers to unknown master {master_name}")
            if region_name not in region_by_name:
                fail_config(f"path refers to unknown region {stringify(region_name)}")
            key = (master_name, region_name)
            if has_value(lookup(seen_paths, key)):
                fail_config(f"duplicate path {master_name}->{stringify(region_name)}")
            seen_paths[key] = True
            region = region_by_name[region_name]
            if master_name not in region.get("access"):
                fail_config(
                    f"path {master_name}->{stringify(region_name)} is not permitted by region access"
                )
            chain = [
                name_value(bridge, "path.bridge")
                for bridge in array_value(
                    path.get("bridges"), f"path {master_name}->{stringify(region_name)}.bridges"
                )
            ]
            if not chain:
                fail_config(f"path {master_name}->{stringify(region_name)} has no bridge")
            protocol = stringify(master_by_name[master_name].get("protocol"))
            width = integer(
                master_by_name[master_name].get("data_width"), f"master {master_name}.data_width"
            )
            cdc_seen = False
            for bridge_name in chain:
                bridge = lookup(bridge_by_name, bridge_name)
                if not has_value(bridge):
                    fail_config(
                        f"path {master_name}->{stringify(region_name)} refers to unknown bridge {stringify(bridge_name)}"
                    )
                if bridge.get("from_protocol") != protocol:
                    fail_config(
                        f"path {master_name}->{stringify(region_name)} protocol mismatch at {stringify(bridge_name)}"
                    )
                if bridge.get("from_width") != width:
                    fail_config(
                        f"path {master_name}->{stringify(region_name)} width mismatch at {stringify(bridge_name)}"
                    )
                protocol = bridge.get("to_protocol")
                width = bridge.get("to_width")
                if not cdc_seen:
                    cdc_seen = bridge.get("cdc")
            target = targets[region.get("target")]
            if protocol != stringify(target.get("protocol")):
                fail_config(
                    f"path {master_name}->{stringify(region_name)} does not reach target protocol"
                )
            if width != integer(
                target.get("data_width"), f"target {stringify(region.get('target'))}.data_width"
            ):
                fail_config(
                    f"path {master_name}->{stringify(region_name)} does not reach target width"
                )
            master_domain = stringify(master_by_name[master_name].get("clock_domain"))
            target_domain = stringify(target.get("clock_domain"))
            cdc_required = master_domain != target_domain or target.get("cdc", False) is True
            if cdc_required and (not has_value(cdc_seen)):
                fail_config(f"path {master_name}->{stringify(region_name)} lacks required CDC")
            return {
                "master": master_name,
                "region": region_name,
                "target": region.get("target"),
                "bridges": chain,
                "cdc": cdc_seen,
                "cdc_required": cdc_required,
            }

        path_data = [parse_explicit_path(path, index) for (path, index) in enumerate_values(paths)]
        if sorted_entries(list(k) for k in seen_paths) != expected_paths:
            fail_config("paths do not cover every permitted master-to-region access")
    return bridge_data, path_data, path_planning


def validate_backend(
    adapter_catalog,
    backend,
    fabric: Fabric,
    master_names,
    masters,
    region_data,
    target_names,
    targets,
):
    if backend not in FABRIC_BACKENDS:
        return
    if backend == "composition":
        required_masters = ["core", "debug", "dma0"]
        required_targets = ["dsram", "sdram", "ahb_window", "apb_sys", "apb_slow"]
        if sorted_entries(master_names) != sorted_entries(required_masters):
            fail_config("composition backend requires the core/debug/dma0 master set")
        if sorted_entries(target_names) != sorted_entries(required_targets):
            fail_config(
                "composition backend requires the dsram/sdram/ahb_window/apb_sys/apb_slow target set"
            )
        if not (
            [
                stringify(masters[index_of(master_names, name)].get("protocol"))
                for name in required_masters
            ]
            == ["axi4", "axi4", "ahb_lite"]
            and [
                integer(
                    masters[index_of(master_names, name)].get("data_width"),
                    "composition master width",
                )
                for name in required_masters
            ]
            == [64, 32, 32]
        ):
            fail_config("composition backend requires AXI64/AXI32/AHB-Lite ingress protocols")
        if [
            [
                stringify(targets[name].get("protocol")),
                integer(targets[name].get("data_width"), f"target {name}.data_width"),
            ]
            for name in required_targets
        ] != [["axi4", 32], ["axi4", 64], ["ahb_lite", 32], ["apb4", 32], ["apb3", 32]]:
            fail_config("composition backend requires AXI32/AXI64/AHB32/APB4/APB3 target contracts")

    else:
        if backend == "typed_fabric" and adapter_catalog is None:
            fail_config("typed fabric planner requires adapter_catalog")
        label = backend.replace("_", " ")
        for kind, entries, limit in (
            ("masters", masters, 8),
            ("targets", targets, 16),
            ("regions", region_data, 32),
        ):
            if len(entries) > limit:
                fail_config(f"{label} planner supports at most {limit} {kind}")
    fabric.validate_target_id(backend, len(masters))
    if backend != "generic_fabric":
        return
    for name, master in zip(master_names, masters, strict=True):
        if not _normalized_axi(master, f"master {name}", fabric.data_width, fabric.local_id_width):
            fail_config(
                f"generic_fabric master {name} must already be normalized AXI{fabric.data_width}/ID{fabric.local_id_width}"
            )
    for name, target in targets.items():
        if not _normalized_axi(target, f"target {name}", fabric.data_width, fabric.target_id_width):
            fail_config(
                f"generic_fabric target {name} must expose normalized AXI{fabric.data_width}/ID{fabric.target_id_width}"
            )


def _normalized_axi(entry, label, width, id_width):
    return (
        entry.get("protocol") == "axi4"
        and integer(entry.get("data_width"), f"{label}.data_width") == width
        and integer(entry.get("id_width"), f"{label}.id_width") == id_width
    )
