"""Project editing, validation and simulation commands."""

import argparse
import contextlib
import io
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

import yaml
from socgen.lib.catalog import catalog_loader
from socgen.lib.cli.project_publication import (
    ROOT,
    atomic_yaml,
    generate,
    inner,
    inside,
    publication_lock,
    reject,
    resolve,
    verify,
)
from socgen.lib.cli.project_reports import cli_error, graph, inspect_project, list_ip
from socgen.lib.project import (
    preset_overlay,
    project_schema_validator,
    project_template,
)
from socgen.lib.support import (
    dig,
    file_hash,
    read_yaml_file,
    read_yaml_text,
    yaml_text,
)

DIAGNOSTICS = {
    "SOCGEN-E420": [
        "address allocation failed",
        "check fixed ranges, alignment, pools and allocation lock",
    ],
    "SOCGEN-E421": [
        "interrupt allocation failed",
        "check source zero, fixed IRQ conflicts and PLIC capacity",
    ],
    "SOCGEN-E422": [
        "catalog contract failed",
        "fix the catalog schema, provider or referenced capability",
    ],
    "SOCGEN-E423": ["project input failed", "fix the project schema, value or CLI argument"],
    "SOCGEN-E424": [
        "generated artifact integrity failed",
        "regenerate, relock or remove a stale output explicitly",
    ],
    "SOCGEN-E425": [
        "composition constraint failed",
        "fix island, alias, dependency or connection ownership",
    ],
    "SOCGEN-E426": [
        "provider registration failed",
        "select a compatible provider and software ABI",
    ],
    "SOCGEN-E427": [
        "clock/reset contract failed",
        "bind every endpoint to a declared compatible domain",
    ],
    "SOCGEN-E428": [
        "software provider contract failed",
        "register a matching driver and self-test adapter",
    ],
    "SOCGEN-E431": [
        "fabric capacity budget failed",
        "increase ID/FIFO capacity or lower outstanding demand",
    ],
    "SOCGEN-E610": ["simulation contract failed", "regenerate the schema-2 simulation contract"],
}


def installed_catalog() -> dict[str, dict]:
    root = ROOT / "soc/catalog"
    if not any(path.name != "core_schema.yaml" for path in root.rglob("*.yaml")):
        return {}
    return catalog_loader.load_directory(str(root))


def doctor() -> None:
    from socgen.lib.artifacts import compile_cache

    count = 0
    for name, cmd in {
        "python": [sys.executable, "--version"],
        "verilator": ["verilator", "--version"],
        "vivado": ["vivado", "-version"],
    }.items():
        try:
            result = subprocess.run(cmd, capture_output=True, text=True, timeout=30)
            ok = result.returncode == 0
            version = (result.stdout or result.stderr or "unknown").splitlines()[0]
        except (OSError, subprocess.TimeoutExpired):
            ok, version = False, "missing or timed out"
        print(f"tool.{name}\t{'PASS' if ok else 'WARN'}\t{version}")
        count += ok
    print(f"tool.pyyaml\tPASS\t{yaml.__version__}")
    entries = installed_catalog()
    print(f"catalog\tPASS\tentries={len(entries)}")
    manifests = list((ROOT / "build/socgen/cache").rglob("manifest.json"))
    invalid = sum(not compile_cache.verify(m.parent) for m in manifests)
    print(
        f"cache\t{'WARN' if invalid else 'PASS'}\tentries={len(manifests)} invalid_manifests={invalid}"
    )
    pids = []
    for p in Path("/proc").glob("[0-9]*"):
        try:
            if (p / "cwd").resolve().is_relative_to(ROOT) and (
                p / "comm"
            ).read_text().strip().startswith(("Vso", "xsim", "xelab")):
                pids.append(p.name)
        except OSError:
            continue
    print(
        f"processes\t{'WARN' if pids else 'PASS'}\tproject_simulators={len(pids)} pids={','.join(pids)}"
    )
    print(
        f"memory\tPASS\ttotal_kib={os.sysconf('SC_PHYS_PAGES') * os.sysconf('SC_PAGE_SIZE') // 1024} soft_percent=60 hard_percent=65"
    )
    print(f"disk\tPASS\tavailable_kib={shutil.disk_usage(ROOT).free // 1024}")
    print(f"SOCGEN_CONFIG_DOCTOR_PASS catalog={len(entries)} tools={count}")


def catalog_entry(name: str) -> dict:
    entry = installed_catalog().get(name)
    if entry is None:
        cli_error(f"unknown Catalog type {name}", "SOCGEN-E422")
    return entry


def add_peripheral(doc: dict, name: str, type_name: str) -> None:
    instances = doc.setdefault("peripherals", {})
    if name in instances:
        cli_error(f"peripheral {name} already exists")
    entry = catalog_entry(type_name)
    protocol = entry["interface"]["default_protocol"]
    item = dict(
        type=type_name,
        enabled=True,
        address="locked_auto",
        irq="auto" if entry["interrupts"]["role"] == "plic_source" else "none",
        access=["core"],
        size=entry["address"]["default_size"],
        protocol=protocol,
    )
    if protocol in ("apb3", "apb4"):
        island = next(
            (key for key, value in doc.get("islands", {}).items() if value["protocol"] == protocol),
            None,
        )
        if island is None:
            cli_error(f"project has no {protocol} island", "SOCGEN-E425")
        item["island"] = island
    else:
        item["clock_domain"] = entry["clocking"]["allowed_domains"][0]
    instances[name] = item


def set_value(doc: dict, assignment: str) -> None:
    path, separator, encoded = assignment.partition("=")
    parts = path.split(".")
    lengths = {"system": 2, "peripherals": 3, "islands": 3, "address_pools": 3}
    if not separator or lengths.get(parts[0]) != len(parts) or not all(parts):
        cli_error(f"unsupported editable path {path}")
    value = read_yaml_text(encoded, source=f"set {path}")
    if type(value) not in (str, int, bool) and not (
        isinstance(value, list) and all(type(v) in (str, int) for v in value)
    ):
        cli_error("set value must be a scalar or scalar array")
    parent = dig(doc, *parts[:-1])
    if not isinstance(parent, dict):
        cli_error(f"unknown configuration object in {path}")
    parent[parts[-1]] = value


def edit_alias(instances: dict, args: argparse.Namespace) -> None:
    device = instances.get(args.peripheral)
    if device is None:
        cli_error(f"unknown peripheral {args.peripheral}")
    aliases = device.get("aliases", [])
    if args.cmd == "remove-alias":
        kept = [alias for alias in aliases if alias["name"] != args.name]
        if len(kept) == len(aliases):
            cli_error("unknown alias")
        if kept:
            device["aliases"] = kept
        else:
            del device["aliases"]
        return
    policy = catalog_entry(device["type"])["address"]
    if not policy.get("aliases") or not policy.get("discrete_windows"):
        cli_error("peripheral does not support discrete alias windows", "SOCGEN-E425")
    if args.name in instances or any(
        a["name"] == args.name for item in instances.values() for a in item.get("aliases", [])
    ):
        cli_error("configuration name already exists", "SOCGEN-E425")
    access = args.access.split(",") if args.access else list(device.get("access", ["core"]))
    device["aliases"] = [*aliases, dict(name=args.name, address=args.address, access=access)]


def edit(args: argparse.Namespace) -> None:
    doc = read_yaml_file(args.project)
    project_schema_validator.validate(doc)
    instances = doc.get("peripherals", {})
    if args.cmd == "add":
        add_peripheral(doc, args.name, args.type)
    elif args.cmd in ("enable", "disable"):
        if args.name not in instances:
            cli_error(f"unknown peripheral {args.name}")
        instances[args.name]["enabled"] = args.cmd == "enable"
    elif args.cmd == "set":
        set_value(doc, args.assignment)
    else:
        edit_alias(instances, args)
    project_schema_validator.validate(doc)
    atomic_yaml(args.project, doc)
    print(
        f"SOCGEN_CONFIG_{args.cmd.upper().replace('-', '_')}_PASS project={args.project.relative_to(ROOT)}"
    )


def simulation(args: argparse.Namespace) -> None:
    contract = read_yaml_file(args.out / "generated/simulation_contract.yaml")
    simulator = args.simulator or contract["run"]["default_simulator"]
    seed = args.seed if args.seed is not None else contract["run"]["seed"]
    if not 0 <= seed <= 0xFFFFFFFF:
        cli_error("seed must fit 32 bits", "SOCGEN-E610")
    work = (
        args.work
        or ROOT
        / "build/socgen/runs"
        / contract["config"]
        / file_hash(args.out / "lock.yaml")[:16]
        / simulator
    )
    if (
        ROOT / "build" not in work.parents
        or work.is_relative_to(args.out)
        or args.out.is_relative_to(work)
    ):
        cli_error("unsafe simulation work directory", "SOCGEN-E610")
    action = "all" if args.cmd == "run" and not (work / "BUILD_PASS").is_file() else args.cmd
    subprocess.run(
        [
            "bash",
            ROOT / "tools/socgen/runtime/run_generated_project.sh",
            args.out,
            work,
            simulator,
            action,
            str(seed),
        ],
        check=True,
    )
    print(
        f"SOCGEN_CONFIG_{args.cmd.upper()}_PASS project={contract['config']} simulator={simulator} work={work.relative_to(ROOT)} seed={seed}"
    )


EDITS = ("enable", "disable", "add", "add-alias", "remove-alias", "set")


def parser() -> argparse.ArgumentParser:
    root = argparse.ArgumentParser(
        prog="socgen",
        description="Compile and verify OpenSoC projects. For component YAML use --config FILE --out DIR.",
    )
    sub = root.add_subparsers(dest="cmd", required=True)
    for cmd in (
        "doctor",
        "list-ip",
        "configure",
        "init",
        "explain",
        "preset",
        *EDITS,
        "inspect",
        "graph",
        "validate",
        "resolve",
        "diff",
        "lock",
        "generate",
        "verify",
        "build",
        "run",
    ):
        p = sub.add_parser(cmd, allow_abbrev=False)
        if cmd in ("init", "preset", "resolve", "generate", "verify", "build", "run"):
            p.add_argument("--out", type=inside, required=True)
        if cmd in ("preset", "generate"):
            p.add_argument("--replace", action="store_true")
        if cmd == "generate":
            p.add_argument("--update-lock", action="store_true")
        if cmd in ("inspect", "graph", "validate", "resolve", "diff", "lock", "generate", *EDITS):
            default = os.getenv("SOCGEN_PROJECT") or None
            p.add_argument("--project", type=inside, default=default, required=not default)
            if cmd not in EDITS:
                p.add_argument("--lock", type=inside)
        if cmd == "inspect":
            p.add_argument("--path")
        if cmd == "graph":
            p.add_argument("--format", choices=("tsv", "dot"), default="tsv")
        if cmd in ("explain", "preset", "enable", "disable"):
            p.add_argument("name")
        if cmd in ("add", "add-alias", "remove-alias"):
            p.add_argument("--name", required=True)
        if cmd in ("add-alias", "remove-alias"):
            p.add_argument("--peripheral", required=True)
        if cmd == "add-alias":
            p.add_argument("--address", required=True)
            p.add_argument("--access")
        if cmd == "add":
            p.add_argument("--type", required=True)
        if cmd == "set":
            p.add_argument("assignment")
        if cmd == "configure":
            p.add_argument("--config", type=inside, default=ROOT / "build/socgen/kconfig/.config")
            p.add_argument("--defaults", action="store_true")
        if cmd == "init":
            p.add_argument("--core", default="external_axi_master")
            p.add_argument("--platform")
            p.add_argument("--name", default="my_soc")
            p.add_argument("--profile", default="project_base")
        if cmd in ("build", "run"):
            p.add_argument("--work", type=inside)
            p.add_argument("--simulator", choices=("verilator", "xsim"))
            p.add_argument("--seed", type=int)
    return root


def main(argv: list[str]) -> None:
    if not argv or argv == ["help"]:
        argv = ["--help"]
    args = parser().parse_args(argv)
    cmd = args.cmd
    if cmd == "verify":
        return verify(args.out)
    if cmd == "doctor":
        return doctor()
    if cmd == "list-ip":
        return list_ip(installed_catalog())
    if cmd in EDITS:
        return edit(args)
    if cmd in ("build", "run"):
        return simulation(args)
    if cmd == "explain":
        code = args.name.upper()
        if code not in DIAGNOSTICS:
            cli_error(f"unknown diagnostic {code}")
        print("code\tmeaning\taction")
        print(code, *DIAGNOSTICS[code], sep="\t")
        return print(f"SOCGEN_CONFIG_EXPLAIN_PASS code={code}")
    if cmd == "configure":
        args.config.parent.mkdir(parents=True, exist_ok=True)
        mode = "olddefconfig" if args.defaults else "menuconfig"
        subprocess.run(
            [
                sys.executable,
                ROOT / "tools/socgen/kconfig_socgen.py",
                "--config",
                args.config,
                mode,
            ],
            check=True,
        )
        return print(f"SOCGEN_CONFIGURE_PASS mode={mode} config={args.config.relative_to(ROOT)}")
    if cmd == "init":
        if args.out.exists():
            cli_error("project already exists")
        if args.profile != "project_base":
            cli_error("unsupported project base")
        template = project_template.build(
            root=str(ROOT),
            name=args.name,
            profile=args.profile,
            provider=args.core,
            platform=args.platform,
        )
        atomic_yaml(args.out, template)
        return print(
            f"SOCGEN_CONFIG_INIT_PASS project={args.out.relative_to(ROOT)} profile={args.profile}"
        )
    scratch = ROOT / "build/socgen"
    scratch.mkdir(exist_ok=True, parents=True)
    if cmd == "preset":
        presets = {f.stem: f for f in (ROOT / "soc/presets").glob("*.yaml")}
        if args.name not in presets:
            cli_error("unknown preset")
        with tempfile.TemporaryDirectory(dir=scratch) as tmp:
            project = Path(tmp) / "project.yaml"
            atomic_yaml(
                project, preset_overlay.expand(str(presets[args.name]), root=str(ROOT))["project"]
            )
            generate(project, Path(tmp) / "allocation.lock.yaml", args.out, True, args.replace)
        verify(args.out)
        return print(
            f"SOCGEN_CONFIG_PRESET_PASS preset={args.name} out={args.out.relative_to(ROOT)}"
        )
    project = args.project
    lock = args.lock or project.with_suffix(".lock.yaml")
    if lock == project:
        reject("project and allocation lock must be separate")
    if cmd == "generate":
        return generate(project, lock, args.out, args.update_lock, args.replace)
    if cmd in ("inspect", "graph"):
        with (
            tempfile.TemporaryDirectory(dir=scratch) as tmp,
            contextlib.redirect_stdout(io.StringIO()),
        ):
            inner(
                "--project",
                project,
                *(["--allocation-lock", lock] if lock.is_file() else []),
                "--out",
                tmp,
            )
            ir = read_yaml_file(Path(tmp) / "resolved_ir.yaml")
        return graph(ir, args.format) if cmd == "graph" else inspect_project(ir, args.path)
    if cmd == "lock":
        with publication_lock(lock):
            result = resolve(project, lock)
            atomic_yaml(lock, result["allocation_lock"])
    else:
        result = resolve(project, lock)
    if cmd == "resolve":
        for name, key in (
            ("resolved_config", "config"),
            ("allocation_lock.candidate", "allocation_lock"),
            ("allocation_diff", "diff"),
        ):
            atomic_yaml(args.out / (name + ".yaml"), result[key])
    if cmd == "diff":
        print(yaml_text(result["diff"]))
    config = result["config"]
    print(
        f"SOCGEN_CONFIG_{cmd.upper()}_PASS project={project.relative_to(ROOT)} name={config['name']} targets={len(config['targets'])} regions={len(config['regions'])} allocation={result['diff']['status']}"
    )
