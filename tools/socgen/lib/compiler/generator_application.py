"""Orchestrate validation, planning, emission and publication of one design."""

import copy
import os
from pathlib import Path

from socgen.lib.compiler import (
    artifact_emission_service,
    compiler,
    generation_manifest,
    input_resolution,
    resolved_ir,
    soc_ir,
    structural_emission_service,
)
from socgen.lib.compiler.config_values import fail_config
from socgen.lib.compiler.generation_metadata import (
    ROOT,
    OutputFiles,
    build_lock,
    generator_components,
    generator_digest,
    replay_script,
    yaml_dump,
)
from socgen.lib.compiler.input_resolution import ResolvedInputs
from socgen.lib.compiler.schema_validator import FABRIC_BACKENDS
from socgen.lib.emitters import filelist_emitter
from socgen.lib.planning import fabric_budget, source_closure_planner, topology_planner
from socgen.lib.support import content_hash, file_hash


def _plan(inputs: ResolvedInputs) -> compiler.PlanningResult:
    backend = inputs.config["backend"]
    if backend not in FABRIC_BACKENDS:
        return compiler.PlanningResult(model=inputs.model)
    settings = inputs.settings
    try:
        return compiler.PlanStage.call(
            model=inputs.model,
            adapter_catalog=inputs.adapter_catalog,
            adapter_plans=inputs.adapter_plans,
            runtime_iterations=settings.runtime_iterations,
            typed_runtime=settings.verification.get("typed_runtime", backend == "typed_fabric")
            is True,
            runtime_profile=settings.runtime_profile,
        )
    except topology_planner.Error as exc:
        fail_config(f"topology planning failed: {exc}", code="SOCGEN-E410")


def _wrappers(names: dict) -> list[str]:
    ordered = [
        *names["typed_chain_wrapper_names"],
        *names["project_provider_design_names"],
        *names["project_provider_simulation_names"],
        names.get("fabric_template_name"),
        names["control_contract_name"],
        names["target_port_contract_name"],
        names["integration_shell_name"],
        *names["composition_file_names"],
    ]
    return [f"generated/{item}" for item in ordered if item is not None]


def _source_closure(inputs: ResolvedInputs, directory: Path, names: dict, wrappers: list[str]):
    config = inputs.config
    file_roles = (
        "package",
        "wiring",
        "instance_contract",
        "control_contract",
        "integration_shell",
        "smoke",
        "target_port_contract",
        "fabric_template",
        "fabric_template_smoke",
        "typed_chain_smoke",
        "wrapper",
        "design_top",
    )
    try:
        return source_closure_planner.plan(
            root=ROOT,
            out_dir=str(directory),
            backend=config["backend"],
            ip_manifests=inputs.manifests,
            master_implementations=config["master_implementations"],
            provider_modes=config["provider_modes"],
            emit_analysis_synthesis=inputs.emit_analysis_synthesis,
            integration_sources=config["filelists"]["integration"],
            wrapper_filelist=wrappers,
            typed_chain_wrapper_names=names["typed_chain_wrapper_names"],
            project_provider_design_names=names["project_provider_design_names"],
            project_provider_simulation_names=names["project_provider_simulation_names"],
            project_provider_simulation_sources=names["project_provider_simulation_sources"],
            runtime_config_enabled=inputs.settings.runtime_config_features.get("enabled") is True,
            profile_resolution_filelist=names.get("profile_resolution_filelist"),
            profile_synthesis_filelist=names.get("profile_synthesis_filelist"),
            names={role: names.get(f"{role}_name") for role in file_roles},
        )
    except source_closure_planner.Error as exc:
        fail_config(f"source-closure planning failed: {exc}", code="SOCGEN-E525")


def _emit_filelists(outputs: OutputFiles, structural_ir, filelists):
    document = copy.deepcopy(structural_ir)
    document["filelists"] = filelists
    ir = resolved_ir.build(document)
    budget = fabric_budget.build(ir)
    outputs.add("generated/fabric_budget.yaml", yaml_dump(budget))
    outputs.add("generated/fabric_budget.md", fabric_budget.render_markdown(budget))
    files = compiler.run_emitter(
        "filelist",
        ir,
        filelist_emitter,
        "SOCGEN-E520",
        "filelist emission",
        context="filelist generation",
        hint="check the design and simulation source lists",
    )
    for name, contents in files.items():
        outputs.add(name, contents)
    outputs.add("resolved_ir.yaml", resolved_ir.dump(ir))
    return ir


def _verify_published_ir(directory: Path, ir: dict):
    try:
        reloaded = resolved_ir.load(str(directory / "resolved_ir.yaml"))
    except resolved_ir.Error as exc:
        fail_config(f"resolved IR serialization failed: {exc}", code="SOCGEN-E420")
    if reloaded != ir:
        fail_config("resolved IR round-trip changed the document", code="SOCGEN-E420")


def _emit_design(inputs: ResolvedInputs, outputs: OutputFiles, lock: dict):
    planning = _plan(inputs)
    if planning.fabric_plan is not None:
        outputs.add("generated/fabric_plan.yaml", yaml_dump(planning.fabric_plan))
    try:
        ir = compiler.IrBuildStage.call(planning=planning)
    except soc_ir.Error as exc:
        fail_config(f"resolved IR mismatch: {exc}")
    structural = structural_emission_service.call(
        ir,
        fabric_backend=inputs.config["backend"] in FABRIC_BACKENDS,
        emit_typed_chain=inputs.adapter_catalog is not None,
    )
    outputs.generated(structural["files"])
    # Binding may attach provider contracts. All later stages consume the bound IR.
    bound_ir = structural["resolved_ir"]
    artifacts = artifact_emission_service.call(bound_ir)
    for group in ("software", "unified_manifest", "report"):
        outputs.generated(artifacts[group])
    platform = artifacts["platform"]
    for name, contents in platform.items():
        outputs.add(name, contents if isinstance(contents, str) else yaml_dump(contents))
    if platform:
        outputs.add(
            "platform.f", "\n".join(name for name in platform if name.endswith(".sv")) + "\n"
        )

    names = structural["names"]
    wrappers = _wrappers(names)
    closure = _source_closure(inputs, outputs.directory, names, wrappers)
    final_ir = _emit_filelists(outputs, bound_ir, closure["filelists"])
    manifest = generation_manifest.render(
        inputs,
        lock=lock,
        names=names,
        artifacts=artifacts,
        wrappers=wrappers,
        metadata=closure["metadata"],
        fabric_plan=planning.fabric_plan,
    )
    outputs.add("manifest.tsv", manifest)
    return final_ir


def _generate(inputs: ResolvedInputs, components: list[str]):
    spec = inputs.model.input_
    directory = Path(spec.request.out or Path(ROOT, "build", "socgen", spec.config_name)).absolute()
    normalized = yaml_dump(inputs.config)
    lock = build_lock(inputs, components, content_hash(normalized))
    outputs = OutputFiles(directory)
    final_ir = _emit_design(inputs, outputs, lock)
    sources = "".join(f"{digest}  {path}\n" for path, digest in inputs.source_digests.items())
    outputs.add("source_manifest.sha256", sources)
    outputs.add("normalized.yaml", normalized)
    outputs.add("replay.sh", replay_script(spec), mode=0o755)

    compiler.PublishStage.prepare(str(directory))
    if spec.input_kind == "project_spec":
        compiler.PublishStage.write(
            str(directory / "project.yaml"), Path(spec.config_path).read_bytes()
        )
    if spec.request.allocation_lock:
        compiler.PublishStage.write(
            str(directory / "allocation_lock.yaml"), Path(spec.request.allocation_lock).read_bytes()
        )

    lock["outputs"] = outputs.publish()
    _verify_published_ir(directory, final_ir)
    compiler.PublishStage.write(str(directory / "lock.yaml"), yaml_dump(lock))
    print(
        f"SOCGEN_GENERATE_PASS config={spec.config_name} out={directory} hash={lock['config_sha256']}"
    )


def main(argv):
    spec = compiler.prepare(argv, root=ROOT, cwd=os.getcwd())
    if isinstance(spec, compiler.Request):
        result = compiler.VerifyStage.call(
            spec,
            root=ROOT,
            component_resolver=generator_components,
            generator_digest=generator_digest,
            sha256=file_hash,
        )
        print(
            f"SOCGEN_VERIFY_PASS config={result.config} outputs={result.outputs} sources={result.sources}"
        )
        return
    components = generator_components(spec.generator_profile)
    inputs = input_resolution.resolve(spec, root=ROOT, components=components)
    if spec.request.check:
        config = inputs.config
        print(
            f"SOCGEN_CHECK_PASS config={spec.config_name} masters={len(config['masters'])} "
            f"targets={len(config['targets'])} regions={len(config['regions'])} sources={len(inputs.source_digests)}"
        )
        return
    _generate(inputs, components)
