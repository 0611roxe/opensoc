"""Resolve project YAML against its platform, catalog and accepted resource allocations."""

from copy import deepcopy
from dataclasses import dataclass
from pathlib import Path

from socgen.lib.artifacts import software_dependencies
from socgen.lib.catalog import (
    capabilities,
    catalog_loader,
    core_catalog_loader,
    software_provider_registry,
    source_bundle_loader,
)
from socgen.lib.compiler import config_loader
from socgen.lib.contracts import fragment_contract
from socgen.lib.project import (
    core_resolution,
    platform_profile_loader,
    project_contracts,
    project_layout,
    project_providers,
    project_resolution,
    project_schema_validator,
)
from socgen.lib.project.allocation_lock import (
    ALLOCATION_SCHEMA,
    allocation_lock,
    diff,
    digest,
    empty_lock,
    load_allocation_lock,
    load_yaml,
    reject_input,
    relative,
    sha256,
)
from socgen.lib.project.project_allocation import Allocations
from socgen.lib.project.project_model import ProjectInputs, resolver_view

SUPPORTED_BASES = {"project_base": "soc/configs/project_base.yaml"}


def inside_file(path: Path, root: Path, label: str) -> Path:
    expanded = path.expanduser().absolute()
    if not expanded.is_file():
        reject_input(f"{label} does not exist: {expanded}", code="SOCGEN-E423")
    real = expanded.resolve()
    if not real.is_relative_to(root):
        reject_input(f"{label} escapes repository", code="SOCGEN-E423")
    return real


def load_inputs(
    project_path: str | Path, root: str | Path, previous_lock_path: str | Path | None
) -> ProjectInputs:
    root = Path(root).resolve(strict=True)
    path = inside_file(Path(project_path), root, "project")
    source = load_yaml(path, "project")
    canonical = project_schema_validator.validate(source)
    soc = root / "soc"
    platform = platform_profile_loader.load(
        soc / "platform_profiles", canonical["platform_profile"]
    )
    project = resolver_view(canonical)
    base_path = SUPPORTED_BASES.get(project["base_profile"])
    if not base_path:
        reject_input(f"unsupported base profile {project['base_profile']}", code="SOCGEN-E423")
    base = config_loader.load(root / base_path, root=root)
    project_contracts.validate_boot_contract(base.config)
    catalog = catalog_loader.load(soc / "catalog")
    entries = catalog["entries"]
    project_contracts.validate_memory_catalog(canonical, entries)
    bundles = source_bundle_loader.load(soc / "source_bundles.yaml", root=root)
    source_bundle_loader.validate_catalog(entries, bundles)
    software_provider_registry.validate_catalog(entries)
    core_catalog = core_catalog_loader.load(soc / "catalog")
    previous = (
        load_allocation_lock(previous_lock_path)
        if previous_lock_path and Path(previous_lock_path).is_file()
        else empty_lock()
    )
    enabled = {name: item for name, item in project["peripherals"].items() if item["enabled"]}
    core = core_resolution.resolve(
        project=canonical, system=project["system"], catalog=core_catalog
    )
    return ProjectInputs(
        root=root,
        path=path,
        source=source,
        canonical=canonical,
        project=project,
        base=base,
        catalog=catalog,
        platform=platform,
        bundles=bundles,
        previous=previous,
        enabled=enabled,
        core=core,
    )


def software_contract(
    inputs: ProjectInputs, implementations: dict[str, dict]
) -> tuple[dict, list[str]]:
    software = deepcopy(inputs.canonical["software"])
    software["generated_headers"] = software_dependencies.generated_headers(
        inputs.canonical["name"]
    )
    primary = [software["startup"], *software["sources"]]
    for source in primary:
        inside_file(inputs.root / source, inputs.root, f"software source {source}")
    sources = primary.copy()
    if software["profile"] == "baremetal_selftest":
        provider_files = set(software_provider_registry.SELFTEST_SUPPORT_SOURCES)
        for name in inputs.enabled:
            binding = software_provider_registry.fetch(implementations[name]["software_adapter"])
            provider_files.update(binding["sources"])
            provider_files.update(binding["headers"])
        for source in sorted(provider_files):
            inside_file(inputs.root / source, inputs.root, f"software provider input {source}")
            sources.append(source)
        software["include_dirs"] = list(
            dict.fromkeys([*software["include_dirs"], "software/socgen/include"])
        )
    dependencies = software_dependencies.collect(
        root=inputs.root,
        sources=sources,
        headers=software["headers"],
        include_dirs=software["include_dirs"],
        generated_headers=software["generated_headers"],
    )
    software["headers"] = sorted(set(dependencies).difference(primary))
    return software, dependencies


def configuration_inputs(
    inputs: ProjectInputs, software: list[str], manifests: list[str]
) -> list[str]:
    soc = inputs.root / "soc"
    paths = [
        inputs.path,
        soc / "project_schema.yaml",
        inputs.platform["source"],
        inputs.platform["schema_source"],
        inputs.bundles["source"],
        *inputs.base.sources,
        *(soc / "catalog").rglob("*.yaml"),
    ]
    sources = {relative(inputs.root, path) for path in paths}
    return sorted(sources.union(software, manifests))


@dataclass(frozen=True)
class ResolvedProject:
    config: dict
    resources: Allocations
    manifests: list[str]
    software: dict
    instances: list[dict]
    roles: dict
    identity: dict


def resolve_model(inputs: ProjectInputs) -> ResolvedProject:
    implementations, roles = project_contracts.validate_instances(inputs)
    manifests = project_providers.provider_manifests(inputs, implementations)
    config = project_layout.base_config(inputs, manifests)
    resources, routes = project_layout.allocate_and_connect(inputs, config)
    software, dependencies = software_contract(inputs, implementations)
    config["configuration_inputs"] = configuration_inputs(inputs, dependencies, manifests)
    instances = project_providers.provider_instances(
        inputs, implementations, config, resources.addresses["allocations"], routes
    )
    identity = project_providers.bind_identity(inputs, config, instances, roles)
    return ResolvedProject(config, resources, manifests, software, instances, roles, identity)


def build_lock(inputs: ProjectInputs, model: ResolvedProject) -> dict:
    return allocation_lock(
        root=inputs.root,
        project_path=inputs.path,
        project=inputs.canonical,
        catalog=inputs.catalog,
        platform_profile=inputs.platform,
        source_bundles=inputs.bundles,
        base_sources=inputs.base.sources,
        address_result=model.resources.addresses,
        interrupt_result=model.resources.interrupts,
        config=model.config,
        provider_instances=model.instances,
        master_instance=inputs.core,
        system_roles=model.roles,
        system_identity=model.identity,
    )


def provenance(inputs: ProjectInputs, model: ResolvedProject, lock: dict) -> dict:
    project, platform, bundles = inputs.canonical, inputs.platform, inputs.bundles
    return {
        "schema": 1,
        "project": relative(inputs.root, inputs.path),
        "project_schema": project["schema"],
        "input_project_schema": project["schema"],
        "base_profile": project["base_profile"],
        "platform_profile": platform["name"],
        "platform_profile_schema": platform["schema"],
        "platform_profile_version": platform["version"],
        "platform_profile_sha256": sha256(platform["source"]),
        "source_bundle_schema": bundles["schema"],
        "source_bundle_sha256": sha256(bundles["source"]),
        "address_policy": inputs.system["address_policy"],
        "allocation_schema": ALLOCATION_SCHEMA,
        "catalog_schema": inputs.catalog["schema"],
        "catalog_version": inputs.catalog["catalog_version"],
        "fragment_abi": fragment_contract.ABI,
        "allocation_sha256": digest(lock),
        "provider_profile": inputs.system["provider_profile"],
        "provider_backend": inputs.system["provider_backend"],
        "provider_composition": capabilities.provider_composition(inputs.enabled, inputs.entries),
        "master_instance": inputs.core,
        "implementation_status": "catalog_real_provider_bound"
        if model.manifests
        else "catalog_structural_provider",
        "instances": model.instances,
        "system_roles": model.roles,
        "system_identity": model.identity,
        "reset_policy": {
            "kind": "static_global",
            "assertion": "asynchronous",
            "domain_release": "synchronous",
            "cpu_release_after_fabric_cycles": 4,
            "cpu_clock_domain": project["cpu"]["clock_domain"],
            "domains": sorted(project["clock_domains"]),
        },
        "sideband_links": project_providers.provider_sideband_links(inputs),
        "cpu": project["cpu"],
        "clock_domains": project["clock_domains"],
        "memories": project["memories"],
        "software_contract": model.software,
        "simulation_contract": project["simulation"],
    }


def resolve(
    *, project_path: str | Path, root: str | Path, previous_lock_path: str | Path | None = None
) -> dict:
    try:
        inputs = load_inputs(project_path, root, previous_lock_path)
        model = resolve_model(inputs)
        lock = build_lock(inputs, model)
        config = {**model.config, "project_resolution": provenance(inputs, model, lock)}
        return project_resolution.build(
            {
                "resolution_schema": project_resolution.SCHEMA,
                "project": inputs.canonical,
                "canonical_project_source": inputs.source,
                "input_project": inputs.canonical,
                "model": config,
                "config": {**config, "schema": 1},
                "allocation_lock": lock,
                "previous_lock": inputs.previous,
                "diff": diff(inputs.previous, lock),
                "sources": config["configuration_inputs"],
            }
        )
    except KeyError as error:
        reject_input(f"project resolution input is missing {error.args[0]}", code="SOCGEN-E423")
