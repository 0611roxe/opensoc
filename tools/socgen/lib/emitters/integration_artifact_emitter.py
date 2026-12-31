import re

import socgen.lib.emitters.contract_emitter as contract_emitter
from socgen.lib.support import (
    csv_text,
    enumerate_values,
    flat_map_values,
    has_value,
    items,
    lookup,
    replace_text,
    sorted_entries,
    stringify,
    unique,
    yaml_text,
)


class Error(Exception):
    pass


def emit(ir):
    try:
        (providers, bindings) = contract_emitter.provider_bindings(ir)
        (irq_bindings, clock_bindings) = contract_emitter.profile_bindings(ir)

        def render_profile(provider):
            profile = provider.get("integration_profile")
            if has_value(profile):
                return [provider["name"], profile]
            return None

        profiles = [
            entry
            for entry in (render_profile(provider) for provider in ir["providers"])
            if entry is not None and entry is not False
        ]
        files = {
            "target_contract.csv": target_contract(ir, providers, bindings),
            "provider_capability.csv": provider_capability(ir, providers, bindings),
            "interrupt_map.csv": interrupt_map(ir),
            "clock_reset_map.csv": clock_reset_map(ir),
            "feature_contract.csv": feature_contract(ir),
            "control_binding_map.csv": control_binding_map(ir, irq_bindings, clock_bindings),
            "integration_binding_map.csv": integration_binding_map(
                ir, bindings, irq_bindings, clock_bindings
            ),
        }
        if profiles:
            files["integration_profile.tsv"] = integration_profile(profiles)
            constraints = flat_map_values(
                profile.get("clock_constraints", []) for (_name, profile) in items(profiles)
            )
            if constraints:
                files["profile_clocks.xdc"] = profile_clocks(profiles, constraints)
        resolution = ir["source_contract"]["integration_profile_resolution"]
        if resolution:
            files["integration_profile_resolution.yaml"] = yaml_dump(
                {"schema": 1, "status": "resolved", "profiles": resolution}
            )
            (simulation, synthesis) = resolved_filelists(resolution)
            files["integration_profile_resolved.f"] = simulation
            files["integration_profile_synthesis.f"] = synthesis
        names = list(files.keys())
        return {
            **files,
            **{
                "file_names": names,
                "profile_clock_constraint_name": "profile_clocks.xdc"
                if "profile_clocks.xdc" in names
                else None,
                "profile_contract_name": "integration_profile.tsv"
                if "integration_profile.tsv" in names
                else None,
                "profile_resolution_name": "integration_profile_resolution.yaml"
                if "integration_profile_resolution.yaml" in names
                else None,
                "profile_resolution_filelist_name": "integration_profile_resolved.f"
                if "integration_profile_resolved.f" in names
                else None,
                "profile_synthesis_filelist_name": "integration_profile_synthesis.f"
                if "integration_profile_synthesis.f" in names
                else None,
            },
        }
    except KeyError as error:
        raise Error(f"resolved IR missing {stringify(error.args[0])}")


def target_contract(ir, providers, bindings):
    _rows_2 = []
    csv = _rows_2
    csv.append(
        [
            "index",
            "name",
            "protocol",
            "data_width",
            "id_width",
            "clock_domain",
            "fabric_port",
            "fabric_index",
            "provider",
            "instance_module",
            "integration_owner",
            "cdc",
        ]
    )
    for target in sorted_entries(ir["targets"], key=lambda entry: entry["index"]):
        endpoint = target["endpoint"]
        name = target["name"]
        binding = lookup(bindings, name)
        csv.append(
            [
                target["index"],
                name,
                endpoint["protocol"],
                endpoint["data_width"],
                endpoint.get("id_width", 0),
                endpoint["clock_domain"],
                binding["fabric_port"] if has_value(binding) else "",
                binding.get("fabric_index") if has_value(binding) else "",
                providers.get(name, ""),
                binding["instance_module"] if has_value(binding) else "",
                binding["integration_owner"] if has_value(binding) else "",
                1 if has_value(endpoint.get("cdc", False)) else 0,
            ]
        )
    return csv_text(_rows_2)


def provider_capability(ir, providers, bindings):
    _rows_3 = []
    csv = _rows_3
    csv.append(
        [
            "target",
            "provider",
            "id_widths",
            "burst_types",
            "max_burst_length",
            "max_outstanding",
            "ordering",
            "posted_write",
            "response",
            "reset_owner",
            "isolation",
            "modes",
            "instance_module",
        ]
    )
    for target in sorted_entries(ir["targets"], key=lambda entry: entry["index"]):
        name = target["name"]
        binding = lookup(bindings, name)
        capabilities = binding and binding.get("capabilities")
        if has_value(capabilities):
            csv.append(
                [
                    name,
                    providers[name],
                    "|".join(map(stringify, capabilities["id_widths"])),
                    "|".join(map(stringify, capabilities["burst_types"])),
                    capabilities["max_burst_length"],
                    capabilities["max_outstanding"],
                    capabilities["ordering"],
                    1 if has_value(capabilities["posted_write"]) else 0,
                    capabilities["response"],
                    capabilities["reset_owner"],
                    1 if has_value(capabilities["isolation"]) else 0,
                    "|".join(map(stringify, capabilities["modes"])),
                    binding["instance_module"],
                ]
            )
        else:
            csv.append(
                [
                    name,
                    providers.get(name, ""),
                    "",
                    "",
                    "",
                    "",
                    "",
                    "",
                    "",
                    "",
                    "",
                    "",
                    binding["instance_module"] if has_value(binding) else "",
                ]
            )
    return csv_text(_rows_3)


def interrupt_map(ir):
    _rows_4 = []
    csv = _rows_4
    if ir["backend"] == "topology_only":
        target = "irq_target"
    else:
        target = "plic_target"
    csv.append(["name", "source", "owner", "clock_domain"] + [target])
    for entry in ir["interrupts"]:
        csv.append(
            [
                entry["name"],
                entry["source"],
                entry["owner"],
                entry["clock_domain"],
                entry["plic_target"],
            ]
        )
    return csv_text(_rows_4)


def clock_reset_map(ir):
    _rows_5 = []
    csv = _rows_5
    csv.append(["domain", "clock", "reset", "source"])
    for name, domain in items(ir["clock_domains"]):
        csv.append([name, domain["clock"], domain["reset"], domain.get("source", "")])
    return csv_text(_rows_5)


def feature_contract(ir):
    cdc = ir["features"]["cdc"]
    qos = ir["features"]["qos"]
    _rows_6 = []
    csv = _rows_6
    csv.append(["feature", "key", "value"])
    csv.append(["cdc", "clock_ratios", "|".join(map(stringify, cdc["clock_ratios"]))])
    csv.append(["cdc", "random_phase", 1 if has_value(cdc["random_phase"]) else 0])
    csv.append(["cdc", "reset_matrix", "|".join(map(stringify, cdc["reset_matrix"]))])
    csv.append(["cdc", "fifo_states", "|".join(map(stringify, cdc["fifo_states"]))])
    csv.append(["qos", "enabled", 1 if has_value(qos["enabled"]) else 0])
    csv.append(["qos", "policy", qos["policy"]])
    csv.append(["qos", "levels", qos["levels"]])
    csv.append(["qos", "aging_cycles", qos["aging_cycles"]])
    csv.append(["qos", "runtime_config", 1 if has_value(qos["runtime_config"]) else 0])
    return csv_text(_rows_6)


def control_binding_map(ir, irq_bindings, clock_bindings):
    _rows_7 = []
    csv = _rows_7
    csv.append(
        [
            "kind",
            "index",
            "name",
            "source_or_domain",
            "owner_or_source",
            "clock_domain",
            "reset_or_target",
            "sync_chain_or_owner",
        ]
    )
    for entry, index in enumerate_values(ir["interrupts"]):
        binding = lookup(irq_bindings, entry["source"])
        csv.append(
            [
                "irq",
                index,
                entry["name"],
                entry["source"],
                entry["owner"],
                stringify(entry["clock_domain"]),
                binding["plic_target"] if has_value(binding) else entry["plic_target"],
                ">".join(map(stringify, binding["sync_chain"]))
                if has_value(binding)
                else ">".join(map(stringify, entry.get("sync_chain", []))),
            ]
        )
    for (name, domain), index in enumerate_values(ir["clock_domains"]):
        binding = lookup(clock_bindings, stringify(name))
        csv.append(
            [
                "clock_reset",
                index,
                name,
                "",
                binding["reset_owner"] if has_value(binding) else domain.get("source", ""),
                "",
                domain["reset"],
                binding["source"] if has_value(binding) else domain.get("source", ""),
            ]
        )
    return csv_text(_rows_7)


def integration_binding_map(ir, bindings, irq_bindings, clock_bindings):
    _rows_8 = []
    csv = _rows_8
    csv.append(
        [
            "kind",
            "name",
            "protocol_or_source",
            "width_or_owner",
            "clock_domain",
            "reset_or_target",
            "fabric_port",
            "fabric_index",
            "module_or_sync",
            "owner",
        ]
    )
    for target in sorted_entries(ir["targets"], key=lambda entry: entry["index"]):
        endpoint = target["endpoint"]
        name = target["name"]
        binding = lookup(bindings, name)
        csv.append(
            [
                "target",
                name,
                endpoint["protocol"],
                endpoint["data_width"],
                endpoint["clock_domain"],
                binding.get("reset_signal") if has_value(binding) else "",
                binding["fabric_port"] if has_value(binding) else "",
                binding.get("fabric_index") if has_value(binding) else "",
                binding["instance_module"] if has_value(binding) else "",
                binding["integration_owner"] if has_value(binding) else "",
            ]
        )
    for entry in ir["interrupts"]:
        binding = lookup(irq_bindings, entry["source"])
        csv.append(
            [
                "irq",
                entry["name"],
                entry["source"],
                entry["owner"],
                entry["clock_domain"],
                binding["plic_target"] if has_value(binding) else entry["plic_target"],
                "",
                "",
                ">".join(map(stringify, binding["sync_chain"]))
                if has_value(binding)
                else ">".join(map(stringify, entry.get("sync_chain", []))),
                entry["owner"],
            ]
        )
    for name, domain in items(ir["clock_domains"]):
        binding = lookup(clock_bindings, stringify(name))
        csv.append(
            [
                "clock_reset",
                name,
                binding["source"] if has_value(binding) else domain.get("source", ""),
                binding["reset_owner"] if has_value(binding) else domain.get("source", ""),
                name,
                domain["reset"],
                "",
                "",
                domain["clock"],
                binding["reset_owner"] if has_value(binding) else domain.get("source", ""),
            ]
        )
    return csv_text(_rows_8)


def profile_clocks(profiles, constraints):
    lines = [
        "# Generated profile timing constraints. Do not edit.",
        "# Virtual clocks document internal domains; they are not board timing signoff.",
    ]
    for binding in constraints:
        name = f"{binding['domain']}_clk"
        period = "%.3f" % (binding["period_ns"],)
        if has_value(binding["virtual"]):
            lines.append(f"create_clock -name {name} -period {stringify(period)}")
        else:
            lines.append(
                f"create_clock -name {name} -period {stringify(period)} [get_ports {{{stringify(binding['port'])}}}]"
            )
    return "\n".join(map(stringify, lines)) + "\n"


def integration_profile(profiles):
    _rows_9 = []
    csv = _rows_9
    csv.append(["profile", "version", "category", "name", "root", "path", "value", "required"])
    for provider_name, profile in items(profiles):
        version = profile["version"]
        tool_value = ";".join(
            map(stringify, [f"{key}={stringify(value)}" for (key, value) in list(profile["tool"])])
        )
        csv.append(
            [provider_name, version, "tool", profile["tool"]["simulator"], "", "", tool_value, 1]
        )
        for root in profile["source_roots"]:
            csv.append(
                [
                    provider_name,
                    version,
                    "source_root",
                    root["name"],
                    "",
                    "",
                    ";".join(
                        map(
                            stringify,
                            [
                                f"kind={stringify(root['kind'])}",
                                f"path={stringify(root.get('path'))}",
                                f"env={stringify(root.get('env'))}",
                            ],
                        )
                    ),
                    1 if has_value(root["required"]) else 0,
                ]
            )
        for include_entry in profile["includes"]:
            csv.append(
                [
                    provider_name,
                    version,
                    "include",
                    "",
                    include_entry["root"],
                    include_entry["path"],
                    "",
                    1,
                ]
            )
        for macro in profile["defines"]:
            csv.append([provider_name, version, "define", macro, "", "", "", 1])
        for macro in profile["synthesis_defines"]:
            csv.append([provider_name, version, "synthesis_define", macro, "", "", "", 1])
        for group in profile["source_groups"]:
            if has_value(group.get("filelist")):
                csv.append(
                    [
                        provider_name,
                        version,
                        "filelist",
                        group["name"],
                        group["root"],
                        group["filelist"],
                        f"base={stringify(group.get('filelist_root'))}",
                        1 if has_value(group["required"]) else 0,
                    ]
                )
            for source in group["files"]:
                csv.append(
                    [
                        provider_name,
                        version,
                        "source",
                        group["name"],
                        group["root"],
                        source,
                        f"compile={stringify(group['compile'])}",
                        1 if has_value(group["required"]) else 0,
                    ]
                )
            for source in group["dependencies"]:
                csv.append(
                    [
                        provider_name,
                        version,
                        "dependency",
                        group["name"],
                        group["root"],
                        source,
                        "role=include",
                        1 if has_value(group["required"]) else 0,
                    ]
                )
        for binding in profile["target_bindings"]:
            value = ";".join(
                map(
                    stringify,
                    [
                        f"protocol={binding['protocol']}",
                        f"width={binding['data_width']}",
                        f"clock={stringify(binding['clock_domain'])}",
                        f"reset={stringify(binding['reset_signal'])}",
                        f"port={stringify(binding['fabric_port'])}",
                        f"index={stringify(binding.get('fabric_index'))}",
                        f"module={stringify(binding['instance_module'])}",
                        f"group={stringify(binding['source_group'])}",
                    ],
                )
            )
            csv.append([provider_name, version, "target", binding["target"], "", "", value, 1])
        for binding in profile["irq_bindings"]:
            value = ";".join(
                map(
                    stringify,
                    [
                        f"source={stringify(binding['source'])}",
                        f"owner={stringify(binding['owner'])}",
                        f"clock={stringify(binding['clock_domain'])}",
                        f"plic_target={stringify(binding['plic_target'])}",
                        f"sync={stringify('>'.join(map(stringify, binding['sync_chain'])))}",
                    ],
                )
            )
            csv.append([provider_name, version, "irq", binding["name"], "", "", value, 1])
        for binding in profile["clock_reset_bindings"]:
            value = ";".join(
                map(
                    stringify,
                    [
                        f"clock={stringify(binding['clock'])}",
                        f"reset={stringify(binding['reset'])}",
                        f"source={stringify(binding['source'])}",
                        f"reset_owner={stringify(binding['reset_owner'])}",
                    ],
                )
            )
            csv.append([provider_name, version, "clock_reset", binding["domain"], "", "", value, 1])
        for binding in profile["clock_constraints"]:
            value = ";".join(
                map(
                    stringify,
                    [
                        f"period_ns={stringify('%.3f' % (binding['period_ns'],))}",
                        f"virtual={stringify(binding['virtual'])}",
                        f"port={stringify(binding.get('port'))}",
                    ],
                )
            )
            csv.append(
                [provider_name, version, "clock_constraint", binding["domain"], "", "", value, 1]
            )
        for top in profile["top_bindings"]:
            value = ";".join(
                map(
                    stringify,
                    [
                        f"module={stringify(top['module'])}",
                        f"testbench={stringify(top['testbench'])}",
                        f"pass_marker={stringify(top['pass_marker'])}",
                    ],
                )
            )
            csv.append([provider_name, version, "top", top["name"], "", "", value, 1])
    return csv_text(_rows_9, "\t")


def resolved_filelists(profiles):
    simulation = []
    synthesis = []
    for profile in profiles:
        for include_entry in profile["includes"]:
            if include_entry.get("status", "resolved") != "resolved":
                continue
            path = f"+incdir+{stringify(include_entry['resolved_path'])}"
            simulation.append(path)
            synthesis.append(path)
        for macro in profile["defines"]:
            simulation.append(f"-d {stringify(macro)}")
        for macro in profile.get("synthesis_defines", []):
            synthesis.append(f"-d {stringify(macro)}")
        for group in profile["source_groups"]:
            if group["status"] != "resolved":
                continue
            mode = group.get("compile", "simulation")
            for source in group["files"]:
                if mode in ["simulation", "both"]:
                    simulation.append(source["resolved_path"])
                if mode in ["synthesis", "both"]:
                    synthesis.append(source["resolved_path"])
    return [
        "\n".join(map(stringify, unique(simulation))) + "\n",
        "\n".join(map(stringify, unique(synthesis))) + "\n",
    ]


def yaml_dump(value):
    return replace_text(yaml_text(value), re.compile("\\A---\\s*\\n"), "", 1)
