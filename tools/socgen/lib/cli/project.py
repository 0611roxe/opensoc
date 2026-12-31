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
from socgen.lib.diagnostics import Error
from socgen.lib.planning import fabric_budget
from socgen.lib.project import (
    preset_overlay,
    project_schema_validator,
    project_template,
)
from socgen.lib.support import (
    dig,
    file_hash,
    flat_map_values,
    group_by,
    has_value,
    items,
    lookup,
    read_yaml_file,
    read_yaml_text,
    stringify,
    unique,
    yaml_text,
)


def inspect_project(ir, path_query):
    if has_value(path_query):
        inspect_path(ir, path_query)
        return None
    print("field\tvalue")
    print("config\t{}".format(stringify(ir["config"])))
    print("backend\t{}".format(stringify(ir["backend"])))
    print(
        "fabric\t{}bit/id{}".format(
            stringify(dig(ir, "fabric", "data_width")),
            stringify(dig(ir, "fabric", "local_id_width")),
        )
    )
    for master in sorted(ir["masters"], key=lambda entry: entry["index"]):
        endpoint = master["endpoint"]
        print(
            "master[{}]\t{}:{}:{}bit:{}".format(
                stringify(master.get("index")),
                stringify(master.get("name")),
                stringify(endpoint.get("protocol")),
                stringify(endpoint.get("data_width")),
                stringify(endpoint.get("clock_domain")),
            )
        )
    for target in sorted(ir["targets"], key=lambda entry: entry["index"]):
        endpoint = target["endpoint"]
        print(
            "target[{}]\t{}:{}:{}bit:{}".format(
                stringify(target.get("index")),
                stringify(target.get("name")),
                stringify(endpoint.get("protocol")),
                stringify(endpoint.get("data_width")),
                stringify(endpoint.get("clock_domain")),
            )
        )
    for region in sorted(ir["regions"], key=lambda entry: entry["start"]):
        print(
            "region\t{}:{}-{}:{}:{}".format(
                stringify(region.get("name")),
                stringify(hex_value(region.get("start"))),
                stringify(hex_value(region.get("end"))),
                stringify(region.get("target")),
                stringify(",".join(map(stringify, region.get("access")))),
            )
        )
    for irq in sorted(
        ir.get("interrupts", []), key=lambda entry: [entry.get("source", 0), entry["name"]]
    ):
        print(
            "irq\t{}:source{}:{}".format(
                stringify(irq.get("name")),
                stringify(irq.get("source", 0)),
                stringify(irq.get("owner", "none")),
            )
        )
    print(
        "SOCGEN_CONFIG_INSPECT_PASS config={} masters={} targets={} regions={}".format(
            stringify(ir["config"]),
            stringify(len(ir["masters"])),
            stringify(len(ir["targets"])),
            stringify(len(ir["regions"])),
        )
    )


def inspect_path(ir, query):
    master_name, target_name, extra = (query.split(":", 2) + ["", ""])[:3]
    if (not stringify(master_name)) or (not stringify(target_name)) or extra:
        cli_error("--path must be MASTER:TARGET", "SOCGEN-E423")
    master = next(((entry) for entry in ir["masters"] if (entry["name"] == master_name)), None)
    target = next(((entry) for entry in ir["targets"] if (entry["name"] == target_name)), None)
    if not (has_value(master)):
        cli_error(f"unknown path master {stringify(master_name)}", "SOCGEN-E423")
    if not (has_value(target)):
        cli_error(f"unknown path target {stringify(target_name)}", "SOCGEN-E423")
    path = next(
        (
            (entry)
            for entry in ir["paths"]
            if ((entry["master"] == master_name) and (entry["target"] == target_name))
        ),
        None,
    )
    if not (has_value(path)):
        cli_error(f"path {stringify(query)} is not reachable", "SOCGEN-E425")
    regions = sorted(
        [
            region
            for region in ir["regions"]
            if ((region["target"] == target_name) and (master_name in region["access"]))
        ],
        key=lambda region: region["start"],
    )
    budget = next(
        ((entry) for entry in fabric_budget.build(ir)["targets"] if (entry["name"] == target_name)),
        None,
    )
    print("field\tvalue")
    print(f"path\t{stringify(query)}")
    print(
        "regions\t{}".format(
            stringify(
                ",".join(
                    map(
                        stringify,
                        [
                            "{}:{}-{}".format(
                                stringify(region.get("name")),
                                stringify(hex_value(region.get("start"))),
                                stringify(hex_value(region.get("end"))),
                            )
                            for region in regions
                        ],
                    )
                )
            )
        )
    )
    print(
        "acl\t{}".format(
            stringify(
                "|".join(
                    map(
                        stringify,
                        unique([",".join(map(stringify, region["access"])) for region in regions]),
                    )
                )
            )
        )
    )
    print(
        "master_endpoint\t{}:{}bit:id{}".format(
            stringify(dig(master, "endpoint", "protocol")),
            stringify(dig(master, "endpoint", "data_width")),
            stringify(dig(master, "endpoint", "id_width")),
        )
    )
    print(
        "target_endpoint\t{}:{}bit:id{}".format(
            stringify(dig(target, "endpoint", "protocol")),
            stringify(dig(target, "endpoint", "data_width")),
            stringify(dig(target, "endpoint", "id_width")),
        )
    )
    print(
        "ingress_adapters\t{}".format(stringify("|".join(map(stringify, master["adapter_chain"]))))
    )
    print(
        "target_adapters\t{}".format(stringify("|".join(map(stringify, target["adapter_chain"]))))
    )
    print(
        "cdc\t{}:depth={}:penalty={}".format(
            stringify("yes" if has_value(path["cdc"]) else "no"),
            stringify(dig(budget, "cdc", "command_fifo_depth") or 0),
            stringify(dig(budget, "cdc", "estimated_penalty_cycles")),
        )
    )
    print(
        "outstanding\trequested={}:limit={}".format(
            stringify(budget.get("requested_outstanding")), stringify(budget.get("path_limit"))
        )
    )
    print(
        "latency\testimated_min={}:budget={}".format(
            stringify(budget.get("estimated_min_latency_cycles")),
            stringify(budget.get("latency_budget_cycles") or "none"),
        )
    )
    return print(
        "SOCGEN_CONFIG_INSPECT_PATH_PASS config={} path={} regions={}".format(
            stringify(ir["config"]), stringify(query), stringify(len(regions))
        )
    )


def graph(ir, format_):
    required = (
        dig(
            ir,
            "source_contract",
            "project_resolution",
            "simulation_contract",
            "master_expectations",
        )
        or {}
    )
    target_domains = dict(
        [target["name"], dig(target, "endpoint", "clock_domain")] for target in ir["targets"]
    )
    master_domains = dict(
        [master["name"], dig(master, "endpoint", "clock_domain")] for master in ir["masters"]
    )
    master_protocols = dict(
        [master["name"], dig(master, "endpoint", "protocol")] for master in ir["masters"]
    )
    instance_targets = dict(
        [instance["name"], instance["target"]]
        for instance in (dig(ir, "source_contract", "project_resolution", "instances") or [])
    )

    def irq_sources(irqs):
        return sorted([irq.get("source", 0) for irq in irqs])

    irq_by_target = {
        key: irq_sources(irqs)
        for key, irqs in group_by(
            ir.get("interrupts", []),
            key=lambda irq: lookup(instance_targets, irq.get("owner", None)),
        ).items()
    }

    def region_edges(region):
        def master_edge(master):
            path = next(
                (
                    (entry)
                    for entry in ir["paths"]
                    if ((entry["master"] == master) and (entry["target"] == region["target"]))
                ),
                None,
            )
            return [
                master,
                region["target"],
                region["name"],
                master_domains[master],
                target_domains[region["target"]],
                ("yes" if (path and path["cdc"]) else "no"),
                master_protocols[master],
                ("required" if has_value(dig(required, master, "required")) else "optional"),
                ",".join(map(stringify, irq_by_target.get(region["target"], []))),
            ]

        return [master_edge(master) for master in region["access"]]

    edges = sorted(flat_map_values(region_edges(region) for region in ir["regions"]))
    if format_ == "dot":
        print("digraph socgen {")
        for (
            master,
            target,
            region,
            master_domain,
            target_domain,
            cdc,
            initiator,
            requirement,
            irq,
        ) in items(edges):
            print(
                f'  "{stringify(master)}" -> "{stringify(target)}" [label="{stringify(region)} {stringify(master_domain)}->{stringify(target_domain)} cdc={stringify(cdc)} initiator={stringify(initiator)} {stringify(requirement)} irq={stringify(irq)}"];'
            )
        print("}")
    else:
        print(
            "master\ttarget\tregion\tmaster_domain\ttarget_domain\tcdc\tinitiator\trequirement\tirq_sources"
        )
        for edge in edges:
            print("\t".join(map(stringify, edge)))
    print(
        "SOCGEN_CONFIG_GRAPH_PASS config={} format={} edges={}".format(
            stringify(ir["config"]), stringify(format_), stringify(len(edges))
        ),
        file=sys.stderr,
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


def list_ip(argv):
    if not (not argv):
        cli_error("list-ip takes no arguments", "SOCGEN-E423")
    entries = installed_catalog()
    print("type\tkind\tinstances\tprotocols\tdefault_size\taliases\tinterrupt_role")
    for type_, entry in items(entries):
        print(
            "\t".join(
                map(
                    stringify,
                    [
                        type_,
                        entry["kind"],
                        "0..{}".format(stringify(dig(entry, "instances", "max"))),
                        ",".join(map(stringify, dig(entry, "interface", "protocols"))),
                        hex_value(dig(entry, "address", "default_size")),
                        ("yes" if has_value(dig(entry, "address", "aliases")) else "no"),
                        dig(entry, "interrupts", "role"),
                    ],
                )
            )
        )
    return print(f"SOCGEN_CONFIG_LIST_IP_PASS entries={stringify(len(entries))}")


def hex_value(value):
    return "0x%x" % (value,)


def cli_error(message, code="SOCGEN-E423"):
    raise Error(message, code=code, context="project CLI")


def installed_catalog():
    root = ROOT / "soc/catalog"
    if not any(path.name != "core_schema.yaml" for path in root.rglob("*.yaml")):
        return {}
    return catalog_loader.load_directory(str(root))


def doctor():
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


def edit(args):
    doc = read_yaml_file(args.project)
    project_schema_validator.validate(doc)
    instances = doc["peripherals"]
    if args.cmd == "add":
        if args.name in instances:
            cli_error(f"peripheral {args.name} already exists")
        entry = installed_catalog().get(args.type)
        if not entry:
            cli_error(f"unknown Catalog type {args.type}", "SOCGEN-E422")
        protocol = entry["interface"]["default_protocol"]
        item = dict(
            type=args.type,
            enabled=True,
            address="locked_auto",
            irq="auto" if entry["interrupts"]["role"] == "plic_source" else "none",
            access=["core"],
            size=entry["address"]["default_size"],
            protocol=protocol,
        )
        if protocol in ("apb3", "apb4"):
            island = next((k for k, v in doc["islands"].items() if v["protocol"] == protocol), None)
            if not island:
                cli_error(f"project has no {protocol} island", "SOCGEN-E425")
            item["island"] = island
        else:
            item["clock_domain"] = entry["clocking"]["allowed_domains"][0]
        instances[args.name] = item
    elif args.cmd in ("enable", "disable"):
        if args.name not in instances:
            cli_error(f"unknown peripheral {args.name}")
        item = instances[args.name]
        if (
            args.cmd == "disable"
            and doc["system"].get("provider_backend") == "instance_adapters"
            and item["type"] in ("clint", "plic", "uart")
        ):
            cli_error(f"cannot disable mandatory peripheral {args.name}", "SOCGEN-E422")
        item["enabled"] = args.cmd == "enable"
    elif args.cmd == "set":
        path, sep, encoded = args.assignment.partition("=")
        parts = path.split(".")
        if not sep or not (
            len(parts) == 2
            and parts[0] == "system"
            or len(parts) == 3
            and parts[0] in ("peripherals", "islands", "address_pools")
        ):
            cli_error(f"unsupported editable path {path}")
        value = read_yaml_text(encoded, source=f"set {path}")
        if not (
            type(value) in (str, int, bool)
            or isinstance(value, list)
            and all(type(v) in (str, int) for v in value)
        ):
            cli_error("set value must be a scalar or scalar array")
        parent = dig(doc, *parts[:-1])
        if not isinstance(parent, dict):
            cli_error(f"unknown configuration object in {path}")
        parent[parts[-1]] = value
    else:
        device = instances.get(args.peripheral)
        if not device:
            cli_error(f"unknown peripheral {args.peripheral}")
        aliases = device.setdefault("aliases", [])
        if args.cmd == "remove-alias":
            kept = [a for a in aliases if a["name"] != args.name]
            if len(kept) == len(aliases):
                cli_error("unknown alias")
            if kept:
                device["aliases"] = kept
            else:
                device.pop("aliases")
        else:
            policy = installed_catalog()[device["type"]]["address"]
            if not policy.get("aliases") or not policy.get("discrete_windows"):
                cli_error("peripheral does not support discrete alias windows", "SOCGEN-E425")
            if args.name in instances or any(
                a["name"] == args.name
                for item in instances.values()
                for a in item.get("aliases", [])
            ):
                cli_error("configuration name already exists", "SOCGEN-E425")
            aliases.append(
                dict(
                    name=args.name,
                    address=args.address,
                    access=args.access.split(",") if args.access else list(device["access"]),
                )
            )
    project_schema_validator.validate(doc)
    atomic_yaml(args.project, doc)
    print(
        f"SOCGEN_CONFIG_{args.cmd.upper().replace('-', '_')}_PASS project={args.project.relative_to(ROOT)}"
    )


def simulation(args):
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


def parser():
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


def main(argv):
    if not argv or argv == ["help"]:
        argv = ["--help"]
    args = parser().parse_args(argv)
    cmd = args.cmd
    if cmd == "verify":
        return verify(args.out)
    if cmd == "doctor":
        return doctor()
    if cmd == "list-ip":
        return list_ip([])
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
