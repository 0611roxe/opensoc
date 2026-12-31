"""Turn validated inputs into a normalized hardware model and its build dependencies."""

import os
from dataclasses import dataclass
from pathlib import Path

import socgen.lib.artifacts.source_inventory as source_inventory_module
import socgen.lib.compiler.compiler as compiler
import socgen.lib.contracts.cfg_abi as cfg_abi_module
import socgen.lib.planning.capability_planner as capability_planner
from socgen.lib.catalog import provider_resolver
from socgen.lib.compiler.address_map import (
    resolve_islands_and_interrupts,
    resolve_regions,
)
from socgen.lib.compiler.config_values import (
    Fabric,
    array_value,
    fail_config,
    integer,
    map_value,
    relative_path,
    stringify_keys,
)
from socgen.lib.compiler.endpoint_resolution import (
    TargetProvider,
    bind_target_providers,
    resolve_endpoints,
)
from socgen.lib.compiler.fabric_paths import plan_paths, validate_backend
from socgen.lib.compiler.integration_profiles import select_integration_profiles
from socgen.lib.compiler.manifest_loader import (
    load_ip_manifests,
)
from socgen.lib.compiler.schema_validator import FABRIC_BACKENDS
from socgen.lib.contracts import verification_settings
from socgen.lib.support import (
    difference,
    dig,
    filtered,
    has_value,
    unique,
)

CFG_ABI = "soc/ip/registers/ocn_cfg_registers.yaml"


@dataclass(frozen=True, kw_only=True)
class ResolvedInputs:
    """Keep build-only inputs out of the serialized hardware model."""

    model: compiler.ResolvedModel
    settings: verification_settings.Settings
    adapter_catalog: dict | None
    manifests: list[dict]
    integration_profiles: list[dict]
    source_digests: dict[str, str]
    inventory_modes: list[str]
    emit_analysis_synthesis: bool

    @property
    def config(self):
        return self.model.normalized


def _archive_sources(compiler_input, root):
    """Archived project inputs travel with the build and have stable file names."""
    overrides = {}
    if compiler_input.input_kind == "project_spec":
        overrides["project.yaml"] = compiler_input.config_path
        lock = compiler_input.request.allocation_lock
        if lock:
            overrides["allocation_lock.yaml"] = lock
    aliases = {
        Path(os.path.relpath(source, root)).as_posix(): name for name, source in overrides.items()
    }
    sources = sorted({aliases.get(path, path) for path in compiler_input.config_sources})
    return sources, overrides, aliases


def _adapter_catalog(config, root):
    if "adapter_catalog" not in config:
        return None, None
    path = relative_path(config["adapter_catalog"])
    try:
        return path, capability_planner.load(os.path.join(root, path))
    except capability_planner.Error as exc:
        fail_config(str(exc))


def _manifests(config, backend, root):
    paths = array_value(config["ip_manifests"], "ip_manifests")
    if backend in FABRIC_BACKENDS:
        builtin = "soc/ip/cdc_por.yaml"
        paths = [builtin, *(path for path in paths if path != builtin)]
    return load_ip_manifests(root, paths)


def validate_software(backend, config, region_data):
    software = map_value(config["software"], "software")
    software_paths = [
        software.get("linker"),
        software.get("startup"),
        *array_value(software.get("sources", []), "software.sources"),
    ]
    if backend == "topology_only" and (not difference(list(software.keys()), ["image_base"])):
        software_paths = []
    software_paths = [relative_path(path) for path in software_paths]
    image_base = integer(software["image_base"], "software.image_base")
    image_region = next(
        (
            entry
            for entry in region_data
            if image_base >= entry.get("start") and image_base < entry.get("end")
        ),
        None,
    )
    if not has_value(image_region):
        fail_config("software.image_base 0x%08x is not contained in a region" % (image_base,))
    return software, software_paths


def _normalized_manifest(manifest: dict, providers: dict[str, TargetProvider]) -> dict:
    entry = {
        "name": manifest.get("name"),
        "path": manifest.get("path"),
        "kind": manifest.get("kind"),
        "interfaces": manifest.get("interfaces"),
        "clocks": manifest.get("clocks"),
        "resets": manifest.get("resets"),
        "sources": manifest.get("sources"),
        "provider_classes": [
            stringify_keys(provider) for provider in manifest.get("provider_classes", [])
        ],
        "target_bindings": [
            {
                "target": binding.get("target"),
                "protocol": binding.get("protocol"),
                "data_width": binding.get("data_width"),
                "clock_domain": binding.get("clock_domain"),
                "fabric_port": binding.get("fabric_port"),
                "fabric_index": binding.get("fabric_index"),
                "instance_module": binding.get("instance_module"),
                "integration_owner": binding.get("integration_owner"),
                "capabilities": providers[binding["target"]].capabilities
                if binding["target"] in providers
                else binding.get("capabilities"),
            }
            for binding in manifest.get("target_bindings")
        ],
    }
    if manifest.get("include_dirs", []):
        entry["include_dirs"] = manifest.get("include_dirs")
    if has_value(manifest.get("profile_dependencies")):
        entry["profile_dependencies"] = manifest.get("profile_dependencies")
    if has_value(manifest.get("integration_profile")):
        entry["integration_profile"] = manifest.get("integration_profile")
    if has_value(manifest.get("master_implementation")):
        implementation = filtered(
            manifest.get("master_implementation"), lambda key, _value: key != "root"
        )
        entry["master_implementation"] = stringify_keys(implementation)
    return entry


def resolve(
    compiler_input: compiler.ValidatedInput, *, root: str, components: list[str]
) -> ResolvedInputs:
    """Validate all references and sources before creating an output directory."""
    config = compiler_input.config
    schema = compiler_input.schema
    backend = compiler_input.backend
    config_source_paths, source_overrides, source_aliases = _archive_sources(compiler_input, root)
    adapter_catalog_path, adapter_catalog = _adapter_catalog(config, root)
    settings = verification_settings.resolve(config)
    ip_manifests = _manifests(config, backend, root)
    fabric = Fabric.parse(config["fabric"])
    endpoints = resolve_endpoints(config, fabric, backend)
    clock_domains = endpoints.clock_domains
    masters, targets = endpoints.master_records, endpoints.target_records
    master_names, target_names = list(endpoints.masters), list(endpoints.targets)
    provider_modes = provider_resolver.modes(config)
    providers = (
        bind_target_providers(endpoints.targets, ip_manifests, provider_modes, backend)
        if adapter_catalog is not None
        else {}
    )
    master_implementations = provider_resolver.resolve_master_implementations(
        masters=masters,
        manifests=ip_manifests,
        modes=provider_modes,
        address_width=fabric.address_width,
    )
    region_names, region_data, reference_map_path = resolve_regions(
        fabric.address_width, config, master_names, target_names, root=root
    )
    bridge_data, path_data, path_planning = plan_paths(
        adapter_catalog,
        config,
        fabric,
        master_names,
        masters,
        region_data,
        target_names,
        targets,
    )
    island_data, peripheral_data, interrupt_data = resolve_islands_and_interrupts(
        fabric.address_width, config, clock_domains, region_data, region_names, targets
    )
    validate_backend(
        adapter_catalog,
        backend,
        fabric,
        master_names,
        masters,
        region_data,
        target_names,
        targets,
    )
    integration_profiles, resolved_integration_profiles = select_integration_profiles(
        clock_domains,
        interrupt_data,
        ip_manifests,
        endpoints.targets,
        root=root,
        resolve=compiler_input.request.resolve_profile,
    )
    software, software_paths = validate_software(backend, config, region_data)
    filelists = map_value(config.get("filelists", {}), "filelists")
    integration_sources = [
        relative_path(path)
        for path in array_value(filelists.get("integration", []), "filelists.integration")
    ]

    def build_configuration_input(path):
        value = relative_path(path)
        return source_aliases.get(value, value)

    configuration_inputs = [
        build_configuration_input(path)
        for path in array_value(config.get("configuration_inputs", []), "configuration_inputs")
    ]
    source_project_schema = integer(
        dig(config, "project_resolution", "project_schema") or schema,
        "project_resolution.project_schema",
    )
    emit_analysis_synthesis = (
        source_project_schema == 2
        and bool(master_implementations)
        and all("synthesis" in implementation["modes"] for implementation in master_implementations)
    )
    if emit_analysis_synthesis:
        source_inventory_modes = unique(provider_modes + ["synthesis"])
    else:
        source_inventory_modes = provider_modes
    use_cfg = (
        backend != "topology_only" or dig(config, "features", "runtime_config", "enabled") is True
    )
    if use_cfg and (not os.path.isfile(os.path.join(root, CFG_ABI))):
        fail_config("the selected backend needs an external configuration ABI")
    source_inventory = source_inventory_module.build(
        root=root,
        software_paths=software_paths,
        integration_sources=integration_sources,
        config_sources=config_source_paths,
        ip_manifests=ip_manifests,
        master_implementations=master_implementations,
        provider_modes=source_inventory_modes,
        configuration_inputs=configuration_inputs,
        generator_components=components,
        reference_map=reference_map_path,
        adapter_catalog=adapter_catalog_path,
        source_overrides=source_overrides,
        extra_sources=[
            "tools/socgen/artifacts/generate_cfg_abi.py",
            CFG_ABI,
        ]
        if use_cfg
        else [],
    )

    cfg_abi = cfg_abi_module.load(os.path.join(root, CFG_ABI)) if use_cfg else None
    normalized = {
        "schema": schema,
        "name": compiler_input.config_name,
        "backend": backend,
        "config_sources": config_source_paths,
        "adapter_catalog": adapter_catalog_path,
        "provider_modes": provider_modes,
        "master_implementations": master_implementations,
        "path_planning": path_planning,
        "project_resolution": stringify_keys(config.get("project_resolution", {})),
        "features": {
            "cdc": {
                "clock_ratios": settings.clock_ratios,
                "random_phase": settings.random_phase,
                "reset_matrix": settings.reset_matrix,
                "fifo_states": settings.fifo_states,
            },
            "qos": {
                "enabled": settings.qos_enabled,
                "policy": settings.qos_policy,
                "levels": settings.qos_levels,
                "aging_cycles": settings.qos_aging_cycles,
                "runtime_config": settings.qos_runtime_config,
            },
            "runtime_config": stringify_keys(settings.runtime_config_features),
        },
        "platform": settings.platform,
        "fabric": config["fabric"],
        "masters": masters,
        "targets": targets,
        "bridges": bridge_data,
        "regions": region_data,
        "paths": path_data,
        "islands": island_data,
        "peripherals": peripheral_data,
        "interrupts": interrupt_data,
        "clock_domains": clock_domains,
        "ip_manifests": [_normalized_manifest(manifest, providers) for manifest in ip_manifests],
        "software": software,
        "configuration_abi": {
            "schema": cfg_abi.schema,
            "address_width": cfg_abi.address_width,
            "data_width": cfg_abi.data_width,
            "id_value": cfg_abi.id_value,
            "version_value": cfg_abi.version_value,
            "registers": cfg_abi.registers,
            "fields": cfg_abi.fields,
        }
        if cfg_abi is not None
        else {},
        "filelists": {"integration": integration_sources},
    }
    normalized["integration_profile_resolution"] = resolved_integration_profiles
    if has_value(reference_map_path):
        normalized["reference_map"] = reference_map_path
    resolved_model = compiler.ResolveStage.call(normalized, input_=compiler_input)

    return ResolvedInputs(
        model=resolved_model,
        settings=settings,
        adapter_catalog=adapter_catalog,
        manifests=ip_manifests,
        integration_profiles=integration_profiles,
        source_digests=source_inventory["digests"],
        inventory_modes=source_inventory_modes,
        emit_analysis_synthesis=emit_analysis_synthesis,
    )
