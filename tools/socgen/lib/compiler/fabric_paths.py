"""Check fabric compatibility and resolve explicit or capability-based routes."""

from dataclasses import asdict, dataclass

from socgen.lib.compiler.address_map import AddressMap, Region
from socgen.lib.compiler.config_values import (
    Fabric,
    array_value,
    fail_config,
    integer,
    map_value,
    name_value,
)
from socgen.lib.compiler.endpoint_resolution import Endpoint, Endpoints
from socgen.lib.compiler.schema_validator import FABRIC_BACKENDS
from socgen.lib.planning import capability_planner
from socgen.lib.support import freeze, stringify


@dataclass(frozen=True, kw_only=True)
class Bridge:
    name: str
    from_protocol: str
    to_protocol: str
    from_width: int
    to_width: int
    cdc: bool

    @classmethod
    def parse(cls, name: str, raw: dict) -> "Bridge":
        name = name_value(name, "bridge.name")
        label = f"bridge {name}"
        entry = map_value(raw, label)
        source, dest = stringify(entry.get("from_protocol")), stringify(entry.get("to_protocol"))
        input_width = integer(entry.get("from_width"), f"{label}.from_width")
        output_width = integer(entry.get("to_width"), f"{label}.to_width")
        if source not in ("axi4", "ahb_lite"):
            fail_config(f"{label} has unsupported input protocol")
        if dest not in ("axi4", "apb3", "apb4", "ahb_lite"):
            fail_config(f"{label} has unsupported output protocol")
        if input_width not in (32, 64) or output_width not in (32, 64):
            fail_config(f"{label} has invalid width")
        if dest != "axi4" and output_width != 32:
            fail_config(f"{label}: {dest} output must be 32-bit")
        return cls(
            name=name,
            from_protocol=source,
            to_protocol=dest,
            from_width=input_width,
            to_width=output_width,
            cdc=entry.get("cdc") is True,
        )


@dataclass(frozen=True, kw_only=True)
class PathPlan:
    mode: str
    bridges: list[dict]
    paths: list[dict]
    adapters: capability_planner.AdapterPlans | None = None


def _auto_path(
    master: Endpoint,
    target: Endpoint,
    region: Region,
    fabric: Fabric,
    plans: capability_planner.AdapterPlans,
) -> dict:
    ingress = plans.masters[master.name]["chain"]
    egress = plans.targets[target.name]["chain"]
    chain = [item for item in (*ingress, "normalized_axi_fabric", *egress) if item != "direct"]
    required = any(
        port.clock_domain != fabric.clock_domain or port.force_cdc for port in (master, target)
    )
    cdc = any("cdc" in adapter for adapter in chain)
    if required and not cdc:
        fail_config(f"auto path {master.name}->{region.name} lacks required CDC")
    return {
        "master": master.name,
        "region": region.name,
        "target": target.name,
        "bridges": chain,
        "cdc": cdc,
        "cdc_required": required,
    }


def _explicit_path(
    master: Endpoint, target: Endpoint, region: Region, raw: dict, bridges: dict[str, Bridge]
) -> dict:
    label = f"path {master.name}->{region.name}"
    if master.name not in region.access:
        fail_config(f"{label} is not permitted by region access")
    chain = [
        name_value(name, "path.bridge")
        for name in array_value(raw.get("bridges"), f"{label}.bridges")
    ]
    if not chain:
        fail_config(f"{label} has no bridge")
    protocol, width = master.protocol, master.data_width
    cdc = False
    for name in chain:
        if name not in bridges:
            fail_config(f"{label} refers to unknown bridge {name}")
        bridge = bridges[name]
        if bridge.from_protocol != protocol:
            fail_config(f"{label} protocol mismatch at {name}")
        if bridge.from_width != width:
            fail_config(f"{label} width mismatch at {name}")
        protocol, width = bridge.to_protocol, bridge.to_width
        cdc |= bridge.cdc
    if protocol != target.protocol:
        fail_config(f"{label} does not reach target protocol")
    if width != target.data_width:
        fail_config(f"{label} does not reach target width")
    required = master.clock_domain != target.clock_domain or master.force_cdc or target.force_cdc
    if required and not cdc:
        fail_config(f"{label} lacks required CDC")
    return {
        "master": master.name,
        "region": region.name,
        "target": target.name,
        "bridges": chain,
        "cdc": cdc,
        "cdc_required": required,
    }


def plan_paths(
    config: dict, fabric: Fabric, endpoints: Endpoints, addresses: AddressMap, catalog: dict | None
) -> PathPlan:
    regions = addresses.regions
    permitted = sorted(
        (master, region.name) for region in regions.values() for master in region.access
    )
    mode = stringify(config.get("path_planning", "explicit"))
    if mode == "capability":
        if catalog is None:
            fail_config("path_planning capability requires adapter_catalog")
        for key in ("bridges", "paths"):
            if key in config:
                fail_config(f"path_planning capability forbids explicit {key}")
        try:
            plans = capability_planner.plan_endpoints(
                catalog,
                fabric.planner_input(),
                masters={
                    name: master.planner_input() for name, master in endpoints.masters.items()
                },
                targets={
                    name: target.planner_input() for name, target in endpoints.targets.items()
                },
                profile=config["fabric"].get("adapter_profile"),
            )
        except capability_planner.Error as error:
            fail_config(str(error))
        paths = [
            _auto_path(
                endpoints.masters[master],
                endpoints.targets[regions[name].target],
                regions[name],
                fabric,
                plans,
            )
            for master, name in permitted
        ]
        return PathPlan(mode=mode, bridges=freeze([]), paths=freeze(paths), adapters=plans)
    if mode != "explicit":
        fail_config(f"unsupported path_planning {mode}")

    entries = map_value(config.get("bridges"), "bridges")
    if not entries:
        fail_config("at least one bridge is required")
    bridges = {}
    for name, entry in entries.items():
        bridge = Bridge.parse(name, entry)
        bridges[bridge.name] = bridge
    seen = set()
    paths = []
    for index, entry in enumerate(array_value(config.get("paths"), "paths")):
        path = map_value(entry, f"path[{index}]")
        master = name_value(path.get("master"), f"path[{index}].master")
        name = name_value(path.get("region"), f"path[{index}].region")
        if master not in endpoints.masters:
            fail_config(f"path refers to unknown master {master}")
        if name not in regions:
            fail_config(f"path refers to unknown region {name}")
        if (master, name) in seen:
            fail_config(f"duplicate path {master}->{name}")
        seen.add((master, name))
        region = regions[name]
        paths.append(
            _explicit_path(
                endpoints.masters[master], endpoints.targets[region.target], region, path, bridges
            )
        )
    if sorted(seen) != permitted:
        fail_config("paths do not cover every permitted master-to-region access")
    return PathPlan(
        mode=mode, bridges=freeze([asdict(b) for b in bridges.values()]), paths=freeze(paths)
    )


def validate_backend(
    backend: str, fabric: Fabric, endpoints: Endpoints, addresses: AddressMap, catalog: dict | None
) -> None:
    if backend not in FABRIC_BACKENDS:
        return
    masters, targets = endpoints.masters, endpoints.targets
    if backend == "composition":
        required_masters = ["core", "debug", "dma0"]
        required_targets = ["dsram", "sdram", "ahb_window", "apb_sys", "apb_slow"]
        if masters.keys() != set(required_masters):
            fail_config("composition backend requires the core/debug/dma0 master set")
        if targets.keys() != set(required_targets):
            fail_config(
                "composition backend requires the dsram/sdram/ahb_window/apb_sys/apb_slow target set"
            )
        if [(masters[n].protocol, masters[n].data_width) for n in required_masters] != [
            ("axi4", 64),
            ("axi4", 32),
            ("ahb_lite", 32),
        ]:
            fail_config("composition backend requires AXI64/AXI32/AHB-Lite ingress protocols")
        if [(targets[n].protocol, targets[n].data_width) for n in required_targets] != [
            ("axi4", 32),
            ("axi4", 64),
            ("ahb_lite", 32),
            ("apb4", 32),
            ("apb3", 32),
        ]:
            fail_config("composition backend requires AXI32/AXI64/AHB32/APB4/APB3 target contracts")
    else:
        if backend == "typed_fabric" and catalog is None:
            fail_config("typed fabric planner requires adapter_catalog")
        label = backend.replace("_", " ")
        for kind, entries, limit in (
            ("masters", masters, 8),
            ("targets", targets, 16),
            ("regions", addresses.regions, 32),
        ):
            if len(entries) > limit:
                fail_config(f"{label} planner supports at most {limit} {kind}")
    fabric.validate_target_id(backend, len(masters))
    if backend == "generic_fabric":
        for master in masters.values():
            if not _normalized_axi(master, fabric.data_width, fabric.local_id_width):
                fail_config(
                    f"generic_fabric master {master.name} must already be normalized AXI{fabric.data_width}/ID{fabric.local_id_width}"
                )
        for target in targets.values():
            if not _normalized_axi(target, fabric.data_width, fabric.target_id_width):
                fail_config(
                    f"generic_fabric target {target.name} must expose normalized AXI{fabric.data_width}/ID{fabric.target_id_width}"
                )


def _normalized_axi(port: Endpoint, width: int, id_width: int) -> bool:
    return port.protocol == "axi4" and port.data_width == width and port.id_width == id_width
