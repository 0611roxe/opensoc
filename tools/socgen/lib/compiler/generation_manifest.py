"""Render the ordered generation manifest from the model and emitted file names."""

from socgen.lib.compiler.input_resolution import ResolvedInputs
from socgen.lib.support import stringify

SOFTWARE_CONTRACTS = (
    "socgen_platform.h",
    "socgen_irqs.h",
    "socgen_linker.ld",
    "socgen_devices.h",
    "socgen_devices.c",
    "socgen_test_registry.h",
    "socgen_test_registry.c",
    "build_contract.yaml",
    "simulation_contract.yaml",
)
REPORTS = (
    "address_map",
    "performance_contract",
    "target_contract",
    "provider_capability",
    "interrupt_map",
    "clock_reset_map",
    "feature_contract",
    "control_binding_map",
    "integration_binding_map",
)


def _source_rows(inputs: ResolvedInputs, lock):
    config = inputs.config
    yield "config", "name", config["name"]
    yield "config", "schema", config["schema"]
    yield "config", "sha256", lock["config_sha256"]
    yield "generator", "source_sha256", lock["generator_sha256"]
    for manifest in inputs.manifests:
        for source in manifest["sources"]:
            yield "ip_source", f"{manifest['name']}:{source}", inputs.source_digests[source]
    for manifest in inputs.manifests:
        yield "ip_manifest", manifest["name"], manifest["path"]
    for implementation in config["master_implementations"]:
        master = implementation["master"]
        yield "master_implementation", master, implementation["provider"]
        for mode in inputs.inventory_modes:
            for source in implementation["sources"][mode]:
                yield "master_source", f"{master}:{mode}:{source}", inputs.source_digests[source]
            for define in implementation["defines"][mode]:
                yield "master_define", f"{master}:{mode}", define
    for key in ("masters", "targets", "regions", "bridges", "paths", "interrupts"):
        yield "topology", key, len(config[key])
    for path, digest in inputs.source_digests.items():
        yield "source", path, digest


def _output_rows(config, names, artifacts, wrappers, metadata, fabric_plan):
    name = config["name"]
    yield "package", f"generated/{names['package_name']}"
    yield "smoke", f"generated/{names['smoke_name']}"
    yield "header", f"generated/{name}.h"
    yield "irq_header", f"generated/{name}_irq.h"
    yield "linker_fragment", f"generated/{name}_memory.ldh"
    yield "linker_script", f"generated/{name}_linker.ld"
    yield "device_tree", f"generated/{name}.dtsi"
    if config["configuration_abi"]:
        yield "cfg_driver_header", f"generated/{name}_ocn_cfg.h"
        yield "cfg_driver_source", f"generated/{name}_ocn_cfg.c"
    for filename in SOFTWARE_CONTRACTS:
        if filename in artifacts["software"]:
            yield "project_software_contract", f"generated/{filename}"
    for filename in sorted(artifacts["unified_manifest"]):
        yield "unified_manifest", f"generated/{filename}"
    yield "resolved_ir", "resolved_ir.yaml"
    for path in artifacts["platform"]:
        yield "platform", path
    if artifacts["platform"]:
        yield "platform_filelist", "platform.f"
    for report in REPORTS:
        yield report, f"generated/{report}.csv"
    if fabric_plan is not None:
        yield "fabric_plan", "generated/fabric_plan.yaml"
    for role, field in (
        ("fabric_template_smoke", "fabric_template_smoke_name"),
        ("typed_chain_smoke", "typed_chain_smoke_name"),
        ("profile_clocks", "profile_clock_constraint_name"),
        ("integration_profile", "profile_contract_name"),
        ("integration_profile_resolution", "profile_resolution_name"),
        ("integration_profile_resolved_filelist", "profile_resolution_filelist_name"),
        ("wiring_contract", "wiring_name"),
        ("target_instance_contract", "instance_contract_name"),
        ("control_binding_contract", "control_contract_name"),
        ("target_port_contract", "target_port_contract_name"),
    ):
        if names.get(field):
            yield role, f"generated/{names[field]}"
    for path in wrappers:
        yield "wrapper", path
    for implementation in config["master_implementations"]:
        configuration = implementation.get("configuration")
        if configuration:
            for filename in configuration["files"]:
                yield "core_configuration", f"generated/{filename}"
    if metadata["vivado_resolved_filelist_name"]:
        yield "vivado_resolved_filelist", metadata["vivado_resolved_filelist_name"]
    yield "smoke_filelist", "smoke.f"
    yield "fabric_budget", "generated/fabric_budget.yaml"
    yield "fabric_budget_report", "generated/fabric_budget.md"
    if names["profile_synthesis_filelist_name"]:
        yield (
            "integration_profile_synthesis_filelist",
            f"generated/{names['profile_synthesis_filelist_name']}",
        )
    if metadata["vivado_synthesis_resolved_filelist_name"]:
        yield (
            "vivado_synthesis_resolved_filelist",
            metadata["vivado_synthesis_resolved_filelist_name"],
        )


def render(inputs, *, lock, names, artifacts, wrappers, metadata, fabric_plan):
    rows = list(_source_rows(inputs, lock))
    rows.extend(
        ("generated", role, path)
        for role, path in _output_rows(
            inputs.config, names, artifacts, wrappers, metadata, fabric_plan
        )
    )
    return "".join("\t".join(map(stringify, row)) + "\n" for row in rows)
