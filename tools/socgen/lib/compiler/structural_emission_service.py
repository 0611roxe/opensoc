import copy

import socgen.lib.catalog.core_configuration as core_configuration
import socgen.lib.compiler.compiler as compiler
import socgen.lib.compiler.resolved_ir as resolved_ir_module
import socgen.lib.diagnostics as diagnostics
import socgen.lib.emitters.composition_emitter as composition_emitter
import socgen.lib.emitters.contract_emitter as contract_emitter
import socgen.lib.emitters.generic_fabric_emitter as generic_fabric_emitter
import socgen.lib.emitters.integration_artifact_emitter as integration_artifact_emitter
import socgen.lib.emitters.integration_emitter as integration_emitter
import socgen.lib.emitters.project_composition_emitter as project_composition_emitter
import socgen.lib.emitters.typed_chain_emitter as typed_chain_emitter
from socgen.lib.support import has_value, items, lookup, stringify


def call(resolved_ir, *, fabric_backend, emit_typed_chain):
    resolved_ir_module.validate(resolved_ir)
    files = {}
    names = {}
    if has_value(fabric_backend):
        merge_files(files, core_configuration.emit(resolved_ir))
        if has_value(emit_typed_chain):
            typed = emit(
                "typed_chain",
                resolved_ir,
                typed_chain_emitter,
                "SOCGEN-E100",
                None,
                method="emit_resolved",
            )
            names["typed_chain_smoke_name"] = typed["smoke_name"]
            names["typed_chain_wrapper_names"] = [
                name
                for name in list(typed["files"].keys())
                if name != names["typed_chain_smoke_name"]
            ]
            merge_files(files, typed["files"])
        else:
            names["typed_chain_wrapper_names"] = []
        provider = bind(resolved_ir)
        merge_files(files, provider["files"])
        names["project_provider_design_names"] = provider["design_names"]
        names["project_provider_simulation_names"] = provider["simulation_names"]
        names["project_provider_simulation_sources"] = provider.get("simulation_sources", [])
        names["project_provider_artifact_names"] = provider.get("artifact_names", [])
        resolved_ir = attach_fragment_contracts(resolved_ir, provider.get("fragment_contracts"))
        generic = emit(
            "generic_fabric",
            resolved_ir,
            generic_fabric_emitter,
            "SOCGEN-E530",
            "generic fabric emission",
        )
        names["fabric_template_name"] = generic["template_name"]
        names["fabric_template_smoke_name"] = generic["smoke_name"]
        for name in [names["fabric_template_name"], names["fabric_template_smoke_name"]]:
            files[name] = generic[name]
    else:
        names["typed_chain_wrapper_names"] = []
        names["project_provider_design_names"] = []
        names["project_provider_simulation_names"] = []
        names["project_provider_simulation_sources"] = []
        names["project_provider_artifact_names"] = []
    contract = emit("contract", resolved_ir, contract_emitter, "SOCGEN-E535", "contract emission")
    merge_named_files(files, contract)
    for key in [
        "package_name",
        "smoke_name",
        "wiring_name",
        "instance_contract_name",
        "control_contract_name",
    ]:
        names[stringify(key)] = contract[key]
    integration_artifact = emit(
        "integration_artifact",
        resolved_ir,
        integration_artifact_emitter,
        "SOCGEN-E537",
        "integration artifact emission",
    )
    merge_named_files(files, integration_artifact)
    for key in [
        "profile_clock_constraint_name",
        "profile_contract_name",
        "profile_resolution_name",
        "profile_resolution_filelist_name",
        "profile_synthesis_filelist_name",
    ]:
        names[stringify(key)] = integration_artifact[key]
    names["profile_resolution_filelist"] = lookup(
        integration_artifact, names["profile_resolution_filelist_name"]
    )
    names["profile_synthesis_filelist"] = lookup(
        integration_artifact, names["profile_synthesis_filelist_name"]
    )
    integration = emit(
        "integration", resolved_ir, integration_emitter, "SOCGEN-E540", "integration emission"
    )
    names["target_port_contract_name"] = integration["contract_name"]
    names["integration_shell_name"] = integration["shell_name"]
    names["target_port_connections"] = [
        f"        .{name}({name})" for name in integration["port_names"]
    ]
    for name in [names["target_port_contract_name"], names["integration_shell_name"]]:
        files[name] = integration[name]
    composition = emit(
        "composition", resolved_ir, composition_emitter, "SOCGEN-E543", "composition emission"
    )
    if composition:
        merge_named_files(files, composition)
        names["composition_file_names"] = composition["file_names"]
        names["design_top_name"] = composition["design_top_name"]
    if not names.get("composition_file_names"):
        names["composition_file_names"] = []
    return compiler.deep_freeze({"resolved_ir": resolved_ir, "files": files, "names": names})


def emit(name, ir, emitter, code, label, *, method="emit"):
    try:

        def render_document(document):
            return getattr(emitter, method)(document)

        return compiler.EmitStage.call(name, ir, callback=render_document).payload
    except getattr(emitter, "Error", RuntimeError) as error:
        if has_value(label):
            message = f"{label} failed: {error}"
        else:
            message = stringify(error)
        raise diagnostics.Error(
            message,
            code=code,
            context="structural emission service",
            hint="fix the ResolvedIR structural contract before emission",
        )


def bind(ir):
    try:

        def build_document(document):
            return project_composition_emitter.emit(document)

        return compiler.BindStage.call(ir, callback=build_document).payload
    except project_composition_emitter.Error as error:
        raise diagnostics.Error(
            f"project provider emission failed: {error}",
            code="SOCGEN-E530",
            context="structural emission service",
            hint="fix provider fragments and required connections before emission",
        )


def attach_fragment_contracts(ir, contracts):
    if not has_value(contracts):
        return ir
    document = copy.deepcopy(ir)
    document["source_contract"]["project_resolution"]["fragment_contracts"] = contracts
    return resolved_ir_module.build(document)


def merge_named_files(files, emission):
    for name in emission["file_names"]:
        files[name] = emission[name]
    return emission["file_names"]


def merge_files(files, additions):
    for name, contents in items(additions):
        files[name] = contents
    return additions
