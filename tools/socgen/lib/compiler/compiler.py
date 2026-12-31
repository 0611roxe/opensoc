"""Typed compiler inputs and results shared by the generator stages."""

import argparse
import copy
import os
from dataclasses import asdict, dataclass
from pathlib import Path

import socgen.lib.artifacts.publish as publish
import socgen.lib.artifacts.software_dependencies as software_dependencies
import socgen.lib.compiler.config_loader as config_loader
import socgen.lib.compiler.resolved_ir as resolved_ir
import socgen.lib.compiler.schema_validator as schema_validator
import socgen.lib.compiler.semantic_validator as semantic_validator
import socgen.lib.compiler.soc_ir as soc_ir
import socgen.lib.diagnostics as diagnostics
import socgen.lib.planning.management_planner as management_planner
import socgen.lib.planning.performance_planner as performance_planner
import socgen.lib.planning.topology_planner as topology_planner
import socgen.lib.project.project_resolution as project_resolution_module
import socgen.lib.project.project_resolver as project_resolver
from socgen.lib.support import (
    absolute_path,
    content_hash,
    dig,
    file_hash,
    freeze,
    is_frozen,
    items,
    parse_int,
    read_yaml_file,
    sorted_entries,
    split_text,
    stringify,
    translate,
    unique,
    yaml_text,
)


@dataclass(frozen=True, kw_only=True)
class Request:
    config: str | None = None
    project: str | None = None
    allocation_lock: str | None = None
    out: str | None = None
    check: bool = False
    verify: str | None = None
    resolve_profile: bool = False

    def to_dict(self):
        return asdict(self)


@dataclass(frozen=True, kw_only=True)
class LoadedInput:
    request: Request
    config_path: str
    config: dict
    config_sources: list[str]
    generator_profile: str
    input_kind: str
    project_resolution: dict | None = None

    def __post_init__(self):
        for field in ("config", "config_sources", "project_resolution"):
            object.__setattr__(self, field, freeze(getattr(self, field)))


@dataclass(frozen=True, kw_only=True)
class ValidatedInput:
    loaded: LoadedInput
    schema: int
    config_name: str
    backend: str

    @property
    def request(self):
        return self.loaded.request

    @property
    def config_path(self):
        return self.loaded.config_path

    @property
    def config(self):
        return self.loaded.config

    @property
    def config_sources(self):
        return self.loaded.config_sources

    @property
    def generator_profile(self):
        return self.loaded.generator_profile

    @property
    def input_kind(self):
        return self.loaded.input_kind

    @property
    def project_resolution(self):
        return self.loaded.project_resolution


@dataclass(frozen=True, kw_only=True)
class ResolvedModel:
    input_: ValidatedInput
    normalized: dict

    def __post_init__(self):
        input_ = self.input_
        object.__setattr__(self, "normalized", freeze(self.normalized))
        if input_.input_kind == "project_spec":
            expected_schema = 2
        else:
            expected_schema = 1
        if self.normalized["schema"] != expected_schema:
            reject_input("resolved model input schema mismatch", "SOCGEN-E103")
        if input_.input_kind == "project_spec":
            resolution = input_.project_resolution
            if not isinstance(resolution, dict):
                reject_input("schema-2 resolved model lacks ProjectResolution", "SOCGEN-E103")
            if not (
                self.normalized["name"] == dig(resolution, "model", "name")
                and self.normalized["project_resolution"]
                == dig(resolution, "model", "project_resolution")
            ):
                reject_input(
                    "schema-2 resolved model differs from ProjectResolution", "SOCGEN-E103"
                )

    @property
    def input_kind(self):
        return self.input_.input_kind

    @property
    def project_resolution(self):
        return self.input_.project_resolution


@dataclass(frozen=True, kw_only=True)
class PlanningResult:
    model: ResolvedModel
    fabric_plan: dict | None = None

    def __post_init__(self):
        if not isinstance(self.model, ResolvedModel):
            reject_input("planning requires a ResolvedModel", "SOCGEN-E103")
        object.__setattr__(self, "fabric_plan", freeze(self.fabric_plan))


@dataclass(frozen=True, kw_only=True)
class StageResult:
    stage: str
    payload: dict

    def __post_init__(self):
        if not self.stage:
            reject_input("compiler stage name must be non-empty", "SOCGEN-E103")
        object.__setattr__(self, "payload", freeze(self.payload))


@dataclass(frozen=True, kw_only=True)
class VerificationResult:
    config: str
    outputs: int
    sources: int


def parse_request(argv, root, cwd):
    parser = argparse.ArgumentParser(prog="socgen", allow_abbrev=False)
    parser.add_argument("-c", "--config")
    parser.add_argument("--project")
    parser.add_argument("--allocation-lock", "--lock")
    parser.add_argument("-o", "--out")
    parser.add_argument("--check", action="store_true")
    parser.add_argument("--verify")
    parser.add_argument("--resolve-profile", action="store_true")
    (values, unknown) = parser.parse_known_args(argv)
    if unknown:
        reject_input("unexpected arguments: " + " ".join(unknown), "SOCGEN-E103")
    if values.config and values.project:
        reject_input("--config and --project are mutually exclusive", "SOCGEN-E103")
    if values.allocation_lock and (not values.project):
        reject_input("--allocation-lock requires --project", "SOCGEN-E103")
    if not values.project and (not values.config):
        values.config = os.path.join(root, "soc/configs/topology.yaml")
    for field in ("config", "project", "allocation_lock", "out", "verify"):
        value = getattr(values, field)
        if value:
            setattr(values, field, absolute_path(value, cwd))
    return Request(**vars(values))


class RequestStage:
    @staticmethod
    def call(argv, root, cwd=None):
        return parse_request(argv, root, cwd)


class LoadStage:
    @staticmethod
    def call(request, *, root):
        if request.verify:
            reject_input("load stage cannot run for a verify-only request", "SOCGEN-E103")
        if request.project:
            adapter = ProjectSpecAdapter
        else:
            adapter = FabricConfigAdapter
        adapted = adapter.call(request, root=root)
        return LoadedInput(
            request=request,
            config_path=adapted["config_path"],
            config=adapted["config"],
            config_sources=adapted["config_sources"],
            generator_profile=adapted["generator_profile"],
            input_kind=adapted["input_kind"],
            project_resolution=adapted.get("project_resolution"),
        )

    @staticmethod
    def relative_source(path, root):
        relative = translate(stringify(os.path.relpath(Path(path), Path(root))), "\\", "/")
        if relative == ".." or relative.startswith("../"):
            reject_input(f"configuration source escapes repository: {path}", "SOCGEN-E102")
        if not relative or relative.startswith("/") or ".." in split_text(relative, "/"):
            reject_input(
                f"configuration source path is invalid: {stringify(relative)}", "SOCGEN-E102"
            )
        return relative


class FabricConfigAdapter:
    @staticmethod
    def call(request, *, root):
        path = request.config
        if not os.path.isfile(path):
            reject_input(f"configuration not found: {path}", "SOCGEN-E101")
        (config, sources) = config_loader.load(path, root=root)
        if dig(config, "project_resolution", "project_schema") == 2:
            profile = "project"
        else:
            profile = "fabric_component"
        return {
            "config_path": path,
            "config": config,
            "config_sources": unique(
                [LoadStage.relative_source(source, root) for source in sources]
            ),
            "generator_profile": profile,
            "input_kind": "fabric_config",
            "project_resolution": None,
        }


class ProjectSpecAdapter:
    @staticmethod
    def call(request, *, root):
        path = request.project
        if not os.path.isfile(path):
            reject_input(f"project does not exist: {path}", "SOCGEN-E101")
        if request.allocation_lock and (not os.path.isfile(request.allocation_lock)):
            reject_input(
                f"allocation lock does not exist: {stringify(request.allocation_lock)}",
                "SOCGEN-E101",
            )
        resolution = project_resolver.resolve(
            project_path=path, root=root, previous_lock_path=request.allocation_lock
        )
        resolution = ProjectSpecAdapter.canonical_project_resolution(resolution, path, root)
        sources = copy.copy(resolution["sources"])
        if request.allocation_lock:
            sources.append(LoadStage.relative_source(request.allocation_lock, root))
        return {
            "config_path": path,
            "config": resolution["model"],
            "config_sources": sorted(unique(sources)),
            "generator_profile": "project",
            "input_kind": "project_spec",
            "project_resolution": resolution,
        }

    @staticmethod
    def canonical_project_resolution(resolution, path, root):
        document = copy.deepcopy(resolution)
        source = LoadStage.relative_source(path, root)
        document["sources"] = sorted(
            unique(["project.yaml" if entry == source else entry for entry in document["sources"]])
        )
        allocation = document["allocation_lock"]
        allocation["project"] = "project.yaml"
        allocation["project_sha256"] = file_hash(path)
        allocation_digest = content_hash(yaml_text(allocation))
        for field in ["model", "config"]:
            provenance = document[field]["project_resolution"]
            provenance["project"] = "project.yaml"
            provenance["allocation_sha256"] = allocation_digest
        return project_resolution_module.build(document)


class ValidateStage:
    @staticmethod
    def call(loaded):
        if loaded.input_kind == "project_spec":
            expected_schemas = [2]
        else:
            expected_schemas = [1]
        top = schema_validator.validate_top_level(loaded.config, schemas=expected_schemas)
        return ValidatedInput(
            loaded=loaded, schema=top["schema"], config_name=top["name"], backend=top["backend"]
        )


class PlanStage:
    @staticmethod
    def call(*, model, adapter_catalog, runtime_iterations, typed_runtime, runtime_profile):
        if not isinstance(model, ResolvedModel):
            reject_input("PlanStage requires a ResolvedModel", "SOCGEN-E103")
        plan = topology_planner.plan(
            normalized=model.normalized,
            adapter_catalog=adapter_catalog,
            runtime_iterations=runtime_iterations,
            typed_runtime=typed_runtime,
            runtime_profile=runtime_profile,
        )
        return PlanningResult(model=model, fabric_plan=plan)


class ResolveStage:
    @staticmethod
    def call(normalized, *, input_):
        try:
            resolved = ResolveStage.string_key_copy(normalized)
            semantic_validator.validate(resolved)
            resolved["performance_contract"] = performance_planner.plan(resolved)
            resolved.get("features")["runtime_config"] = management_planner.plan(resolved)
            return ResolvedModel(input_=input_, normalized=resolved)
        except semantic_validator.Error as exception:
            return ResolveStage.reject_input(
                f"semantic validation failed: {exception}", "SOCGEN-E210"
            )
        except performance_planner.Error as exception:
            return ResolveStage.reject_input(
                f"performance planning failed: {exception}", "SOCGEN-E430"
            )
        except management_planner.Error as exception:
            return ResolveStage.reject_input(
                f"management planning failed: {exception}", "SOCGEN-E440"
            )

    @staticmethod
    def string_key_copy(value):
        if isinstance(value, dict):
            return {
                stringify(key): ResolveStage.string_key_copy(child) for (key, child) in items(value)
            }
        if isinstance(value, list):
            return [ResolveStage.string_key_copy(child) for child in value]
        return value

    @staticmethod
    def reject_input(message, code):
        raise diagnostics.Error(
            message,
            code=code,
            context="compiler resolve stage",
            hint="fix the normalized topology or its performance and management contracts",
        )


class IrBuildStage:
    @staticmethod
    def call(*, planning):
        if not isinstance(planning, PlanningResult):
            reject_input("IrBuildStage requires a PlanningResult", "SOCGEN-E103")
        model = planning.model
        if model.input_kind == "project_spec":
            return soc_ir.build_from_project_resolution(
                resolution=model.project_resolution,
                resolved_model=model.normalized,
                fabric_plan=planning.fabric_plan,
            )
        return soc_ir.build(normalized=model.normalized, fabric_plan=planning.fabric_plan)


class BindStage:
    @staticmethod
    def call(ir, callback=None):
        if callback is None:
            reject_input("BindStage requires a binding block", "SOCGEN-E103")
        require_resolved_ir(ir, stage="BindStage")
        return StageResult(stage="bind", payload=callback(ir))


class EmitStage:
    @staticmethod
    def call(name, ir, callback=None):
        if callback is None:
            reject_input("EmitStage requires an emitter block", "SOCGEN-E103")
        require_resolved_ir(ir, stage=f"EmitStage({name})")
        return StageResult(stage=f"emit:{name}", payload=callback(ir))


def run_emitter(name, ir, emitter, code, label, *, context, hint, method="emit"):
    """Run one emitter at the validated IR boundary and preserve its diagnostic cause."""
    callback = getattr(emitter, method)
    try:
        return EmitStage.call(name, ir, callback=callback).payload
    except getattr(emitter, "Error", RuntimeError) as error:
        message = f"{label} failed: {error}" if label else str(error)
        raise diagnostics.Error(message, code=code, context=context, hint=hint) from error


class PublishStage:
    @staticmethod
    def prepare(path):
        return publish.prepare_candidate(path)

    @staticmethod
    def write(path, contents, *, mode=None):
        return publish.write_candidate(path, contents, mode=mode)


class VerifyStage:
    @staticmethod
    def call(request, *, root, component_resolver, generator_digest, sha256):
        try:
            if not (isinstance(request, Request) and request.verify):
                reject_input("VerifyStage requires a verify-only Request", "SOCGEN-E103")
            directory = request.verify
            lock_path = os.path.join(directory, "lock.yaml")
            if not os.path.isfile(lock_path):
                reject_input(f"lock file does not exist: {stringify(lock_path)}", "SOCGEN-E100")
            lock = read_yaml_file(lock_path)
            VerifyStage.require_hash(lock, "lock")
            if VerifyStage.integer(lock.get("lock_schema"), "lock_schema") != 1:
                reject_input("lock schema is unsupported", "SOCGEN-E100")
            if not stringify(lock.get("config")):
                reject_input("lock config is missing", "SOCGEN-E100")
            profile = lock.get("generator_profile", "fabric_component")
            components = component_resolver(profile)
            locked_components = VerifyStage.require_hash(
                lock.get("generator_sources"), "lock.generator_sources"
            )
            if sorted(locked_components) != sorted_entries(components):
                reject_input("lock generator source set does not match its profile", "SOCGEN-E100")
            if lock.get("generator_sha256") != generator_digest(components):
                reject_input("lock generator hash does not match current generator", "SOCGEN-E100")
            sources = VerifyStage.require_hash(lock.get("sources"), "lock.sources")
            for path, expected in items(sources):
                if lock.get("input_kind") == "project_spec" and path in [
                    "project.yaml",
                    "allocation_lock.yaml",
                ]:
                    source = os.path.join(directory, path)
                else:
                    source = os.path.join(root, VerifyStage.relative_path(path))
                if not os.path.isfile(source):
                    reject_input(f"locked source does not exist: {path}", "SOCGEN-E100")
                if sha256(source) != expected:
                    reject_input(f"source checksum mismatch: {path}", "SOCGEN-E100")
            outputs = VerifyStage.require_hash(lock.get("outputs"), "lock.outputs")
            for path, expected in items(outputs):
                output = os.path.join(directory, VerifyStage.relative_path(path))
                if not os.path.isfile(output):
                    reject_input(f"generated output does not exist: {path}", "SOCGEN-E100")
                if sha256(output) != expected:
                    reject_input(f"generated output checksum mismatch: {path}", "SOCGEN-E100")
            contract_path = os.path.join(directory, "generated/build_contract.yaml")
            if "generated/build_contract.yaml" in outputs:
                contract = read_yaml_file(contract_path)
                if contract.get("project_schema") == 2:
                    software_dependencies.verify_contract(root=root, contract=contract)
            return VerificationResult(
                config=lock["config"], outputs=len(outputs), sources=len(sources)
            )
        except ValueError as exception:
            return reject_input(
                f"lock YAML is invalid: {exception}",
                "SOCGEN-E100",
            )

    @staticmethod
    def require_hash(value, label):
        if not isinstance(value, dict):
            reject_input(f"{label} must be a map", "SOCGEN-E100")
        return value

    @staticmethod
    def integer(value, label):
        try:
            if type(value) is int:
                return value
            return parse_int(stringify(value), 0)
        except (ValueError, TypeError):
            return reject_input(f"{label} must be an integer", "SOCGEN-E100")

    @staticmethod
    def relative_path(path):
        value = stringify(path)
        if not value or value.startswith("/"):
            reject_input(f"path must be repository-relative: {stringify(value)}", "SOCGEN-E100")
        if ".." in split_text(value, "/"):
            reject_input(f"path escapes repository: {stringify(value)}", "SOCGEN-E100")
        return value


def prepare(argv, *, root, cwd=None):
    request = RequestStage.call(argv, root=root, cwd=cwd)
    if request.verify:
        return request
    return ValidateStage.call(LoadStage.call(request, root=root))


def deep_freeze(value):
    return freeze(value)


def require_resolved_ir(ir, *, stage):
    try:
        if not (isinstance(ir, dict) and is_frozen(ir)):
            reject_input(f"{stage} requires an immutable ResolvedIR v2", "SOCGEN-E103")
        resolved_ir.validate(ir)
        return ir
    except resolved_ir.Error as exception:
        return reject_input(f"{stage} requires a valid ResolvedIR v2: {exception}", "SOCGEN-E103")


def reject_input(message, code):
    raise diagnostics.Error(
        message,
        code=code,
        context="compiler input pipeline",
        hint="fix the command line or configuration before planning the SoC",
    )
