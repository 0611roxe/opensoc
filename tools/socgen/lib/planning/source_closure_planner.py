import os
from pathlib import Path

from socgen.lib.support import (
    absolute_path,
    basename,
    difference,
    flat_map_values,
    freeze,
    has_value,
    lookup,
    stringify,
    unique,
)


class Error(Exception):
    pass


def plan(**context):
    try:
        root = absolute_path(fetch(context, "root"))
        out_dir = absolute_path(fetch(context, "out_dir"))
        backend = stringify(fetch(context, "backend"))
        ip_manifests = fetch(context, "ip_manifests")
        master_implementations = context.get("master_implementations", [])
        provider_modes = context.get("provider_modes", ["simulation", "synthesis"])
        emit_analysis_synthesis = context.get("emit_analysis_synthesis", False) is True
        integration_sources = fetch(context, "integration_sources")
        names = fetch(context, "names")
        wrapper_filelist = fetch(context, "wrapper_filelist")
        typed_chain_wrapper_names = fetch(context, "typed_chain_wrapper_names")
        project_provider_design_names = context.get("project_provider_design_names", [])
        project_provider_simulation_names = context.get("project_provider_simulation_names", [])
        project_provider_simulation_sources = context.get("project_provider_simulation_sources", [])

        def build_output_relative(path):
            return stringify(os.path.relpath(Path(os.path.join(root, path)), Path(out_dir)))

        output_relative = build_output_relative

        def build_generated(name):
            return f"generated/{name}"

        generated = build_generated
        filelists = {}
        metadata = {
            "verilator_fabric_filelist_name": None,
            "vivado_resolved_filelist_name": None,
            "vivado_synthesis_resolved_filelist_name": None,
        }
        provider_simulation_sources = unique(
            flat_map_values(
                implementation["sources"].get("simulation", [])
                for implementation in master_implementations
            )
        )
        provider_synthesis_sources = unique(
            flat_map_values(
                implementation["sources"].get("synthesis", [])
                for implementation in master_implementations
            )
        )
        provider_simulation_defines = unique(
            flat_map_values(
                implementation["defines"].get("simulation", [])
                for implementation in master_implementations
            )
        )
        provider_synthesis_defines = unique(
            flat_map_values(
                implementation["defines"].get("synthesis", [])
                for implementation in master_implementations
            )
        )
        analysis_synthesis_available = (
            emit_analysis_synthesis
            and bool(master_implementations)
            and all(
                "synthesis" in implementation.get("modes", provider_modes)
                and bool(implementation["sources"].get("synthesis", []))
                for implementation in master_implementations
            )
        )
        synthesis_requested = "synthesis" in provider_modes
        if has_value(synthesis_requested):
            provider_design_sources = provider_synthesis_sources
        else:
            provider_design_sources = provider_simulation_sources
        if has_value(synthesis_requested):
            provider_design_defines = provider_synthesis_defines
        else:
            provider_design_defines = provider_simulation_defines
        provider_include_dirs = [
            f"+incdir+{stringify(output_relative(path))}"
            for path in manifest_include_dirs(ip_manifests, ["master_implementation_provider"])
        ]
        if any(implementation.get("configuration") for implementation in master_implementations):
            generated_provider_include = ["+incdir+generated"]
        else:
            generated_provider_include = []
        provider_include_entries = provider_include_dirs + generated_provider_include
        if master_implementations:
            simulation_entries = (
                [f"+define+{stringify(define)}" for define in provider_simulation_defines]
                + provider_include_entries
                + [output_relative(path) for path in provider_simulation_sources]
            )
            filelists["master_provider_simulation.f"] = render(native_entries(simulation_entries))
            if "synthesis" in provider_modes or analysis_synthesis_available:
                synthesis_entries = (
                    [f"+define+{stringify(define)}" for define in provider_synthesis_defines]
                    + provider_include_entries
                    + [output_relative(path) for path in provider_synthesis_sources]
                )
                filelists["master_provider_synthesis.f"] = render(native_entries(synthesis_entries))
        smoke_sources = [
            generated(names["package"]),
            generated(names["wiring"]),
            generated(names["instance_contract"]),
            generated(names["control_contract"]),
            generated(names["integration_shell"]),
            generated(names["smoke"]),
        ]
        filelists["verilator.f"] = render(smoke_sources)
        filelists["smoke.f"] = render(smoke_sources)

        def build_profile_simulation_source(manifest):
            if manifest.get("kind") == "integration_profile":
                return flat_map_values(
                    group["files"]
                    for group in [
                        group
                        for group in [
                            group
                            for group in manifest["integration_profile"]["source_groups"]
                            if group["root"] == "workspace"
                        ]
                        if profile_compile_mode_ok(group.get("compile", "simulation"), "simulation")
                    ]
                )
            return manifest.get("sources")

        profile_simulation_sources = (
            flat_map_values(build_profile_simulation_source(manifest) for manifest in ip_manifests)
            + provider_simulation_sources
        )
        profile_simulation_incdirs = [
            f"+incdir+{stringify(output_relative(path))}"
            for path in manifest_include_dirs(
                ip_manifests, ["rtl", "vendor", "simulation", "master_implementation_provider"]
            )
        ]
        vivado_external_sources = [
            output_relative(path)
            for path in unique(integration_sources + profile_simulation_sources)
        ]
        vivado_sources = unique(
            [f"-d {stringify(define)}" for define in provider_simulation_defines]
            + generated_provider_include
            + profile_simulation_incdirs
            + smoke_sources
            + wrapper_filelist
            + vivado_external_sources
        )
        profile_resolution = context.get("profile_resolution_filelist")
        if has_value(profile_resolution):
            vivado_sources.extend(content_lines(profile_resolution))
            metadata["vivado_resolved_filelist_name"] = "vivado_resolved.f"
            filelists["vivado_resolved.f"] = render(resolve_vivado_sources(vivado_sources, out_dir))
        profile_synthesis = context.get("profile_synthesis_filelist")
        if profile_synthesis and "synthesis" in provider_modes:
            synthesis_manifest_sources = [
                output_relative(path)
                for path in flat_map_values(
                    manifest.get("sources")
                    for manifest in [
                        manifest
                        for manifest in ip_manifests
                        if manifest.get("kind") in ["rtl", "vendor"]
                    ]
                )
            ]
            synthesis_sources = unique(
                [
                    *[f"-d {stringify(define)}" for define in provider_synthesis_defines],
                    *[
                        generated(names["package"]),
                        generated(names["wiring"]),
                        generated(names["instance_contract"]),
                        generated(names["control_contract"]),
                        generated(names["target_port_contract"]),
                    ],
                    *wrapper_filelist,
                    *synthesis_manifest_sources,
                    *[output_relative(path) for path in provider_synthesis_sources],
                    *content_lines(profile_synthesis),
                ]
            )
            metadata["vivado_synthesis_resolved_filelist_name"] = "vivado_synthesis_resolved.f"
            filelists["vivado_synthesis_resolved.f"] = render(
                resolve_vivado_sources(synthesis_sources, out_dir)
            )
        if backend == "composition":
            design_manifest = manifest_sources(ip_manifests, ["rtl", "vendor"])
            simulation_manifest = manifest_sources(ip_manifests, ["simulation"])
            design_manifest_incdirs = [
                f"+incdir+{stringify(output_relative(path))}"
                for path in manifest_include_dirs(ip_manifests, ["rtl", "vendor"])
            ]
            simulation_manifest_incdirs = [
                f"+incdir+{stringify(output_relative(path))}"
                for path in manifest_include_dirs(ip_manifests, ["simulation"])
            ]
            design_generated = [
                generated(names["package"]),
                generated(names["fabric_template"]),
                *[generated(name) for name in typed_chain_wrapper_names],
                generated(names["design_top"]),
            ]
            design = (
                [f"+define+{stringify(define)}" for define in provider_design_defines]
                + provider_include_entries
                + design_manifest_incdirs
                + [output_relative(path) for path in design_manifest]
                + [output_relative(path) for path in provider_design_sources]
                + design_generated
            )
            simulation = (
                [f"+define+{stringify(define)}" for define in provider_simulation_defines]
                + provider_include_entries
                + difference(
                    difference(
                        design,
                        [f"+define+{stringify(define)}" for define in provider_design_defines],
                    ),
                    [
                        output_relative(path)
                        for path in difference(provider_design_sources, provider_simulation_sources)
                    ],
                )
                + [output_relative(path) for path in provider_simulation_sources]
                + [generated(names["fabric_template_smoke"]), generated(names["typed_chain_smoke"])]
                + simulation_manifest_incdirs
                + [output_relative(path) for path in simulation_manifest]
            )
            add_backend_filelists(filelists, design, simulation)
        elif backend == "generic_fabric" or backend == "typed_fabric":
            design_manifest = manifest_sources(ip_manifests, ["rtl", "vendor"])
            simulation_manifest = manifest_sources(ip_manifests, ["simulation"])
            design_manifest_incdirs = [
                f"+incdir+{stringify(output_relative(path))}"
                for path in manifest_include_dirs(ip_manifests, ["rtl", "vendor"])
            ]
            simulation_manifest_incdirs = [
                f"+incdir+{stringify(output_relative(path))}"
                for path in manifest_include_dirs(ip_manifests, ["simulation"])
            ]
            typed_generated = []
            verilator_options = []
            vivado_options = []
            design = (
                [f"+define+{stringify(define)}" for define in provider_design_defines]
                + provider_include_entries
                + design_manifest_incdirs
                + [output_relative(path) for path in design_manifest]
                + [output_relative(path) for path in provider_design_sources]
                + [generated(names["package"]), generated(names["fabric_template"])]
                + [generated(name) for name in typed_chain_wrapper_names]
                + [generated(name) for name in project_provider_design_names]
                + typed_generated
            )
            simulation = (
                [f"+define+{stringify(define)}" for define in provider_simulation_defines]
                + provider_include_entries
                + difference(
                    difference(
                        design,
                        [f"+define+{stringify(define)}" for define in provider_design_defines],
                    ),
                    [
                        output_relative(path)
                        for path in difference(provider_design_sources, provider_simulation_sources)
                    ],
                )
                + [output_relative(path) for path in provider_simulation_sources]
                + [generated(names["fabric_template_smoke"]), generated(names["typed_chain_smoke"])]
                + [output_relative(path) for path in project_provider_simulation_sources]
                + [generated(name) for name in project_provider_simulation_names]
                + simulation_manifest_incdirs
                + [output_relative(path) for path in simulation_manifest]
            )
            filelists["design.f"] = render(unique(verilator_options + design))
            filelists["verilator.f"] = render(unique(verilator_options + simulation))
            filelists["vivado.f"] = render(native_entries(unique(vivado_options + simulation)))
            if has_value(analysis_synthesis_available):
                synthesis_design = (
                    [f"+define+{stringify(define)}" for define in provider_synthesis_defines]
                    + provider_include_entries
                    + design_manifest_incdirs
                    + [output_relative(path) for path in design_manifest]
                    + [output_relative(path) for path in provider_synthesis_sources]
                    + [generated(names["package"]), generated(names["fabric_template"])]
                    + [generated(name) for name in typed_chain_wrapper_names]
                    + [generated(name) for name in project_provider_design_names]
                    + typed_generated
                )
                filelists["synthesis.f"] = render(unique(verilator_options + synthesis_design))
        else:
            filelists["vivado.f"] = render(native_entries(vivado_sources))
        return freeze({"filelists": filelists, "metadata": metadata})
    except KeyError as error:
        raise Error(f"source-closure planning missing {stringify(error.args[0])}")
    except ValueError as error:
        raise Error(f"source-closure planning failed: {error}")


def add_backend_filelists(filelists, design, simulation):
    filelists["design.f"] = render(unique(design))
    filelists["verilator.f"] = render(unique(simulation))
    filelists["vivado.f"] = render(native_entries(unique(simulation)))
    return filelists["vivado.f"]


def resolve_vivado_sources(entries, out_dir):
    options = []
    packages = []
    files = []
    seen = {}
    for entry in entries:
        if not stringify(entry):
            continue
        if entry.startswith("+incdir+"):
            normalized = f"-i {stringify(absolute_path(entry.removeprefix('+incdir+'), out_dir))}"
        elif entry.startswith("+define+"):
            normalized = f"-d {stringify(entry.removeprefix('+define+'))}"
        elif entry.startswith("-d "):
            normalized = entry
        elif os.path.isabs(Path(entry)):
            normalized = absolute_path(entry)
        else:
            normalized = absolute_path(entry, out_dir)
        if has_value(lookup(seen, normalized)):
            continue
        seen[normalized] = True
        if normalized.startswith(("-i ", "-d ")):
            options.append(normalized)
        elif basename(normalized).endswith("_pkg.sv"):
            packages.append(normalized)
        else:
            files.append(normalized)
    return options + packages + files


def manifest_sources(manifests, kinds):
    return flat_map_values(
        manifest.get("sources")
        for manifest in [manifest for manifest in manifests if manifest.get("kind") in kinds]
    )


def manifest_include_dirs(manifests, kinds):
    return unique(
        flat_map_values(
            manifest.get("include_dirs", [])
            for manifest in [manifest for manifest in manifests if manifest.get("kind") in kinds]
        )
    )


def native_entries(entries):
    return [
        f"-i {stringify(entry.removeprefix('+incdir+'))}"
        if entry.startswith("+incdir+")
        else f"-d {stringify(entry.removeprefix('+define+'))}"
        if entry.startswith("+define+")
        else entry
        for entry in entries
    ]


def profile_compile_mode_ok(declared, requested):
    return stringify(declared) == "both" or stringify(declared) == requested


def content_lines(contents):
    return [element for element in stringify(contents).splitlines(True) if bool(element)]


def render(entries):
    return "\n".join(map(stringify, entries)) + "\n"


def fetch(context, key):
    return context[key]
