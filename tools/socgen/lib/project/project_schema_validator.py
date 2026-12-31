import re

import socgen.lib.diagnostics as diagnostics
from socgen.lib.support import (
    as_dict,
    difference,
    dig,
    filtered,
    find_match,
    flat_map_values,
    has_value,
    intersection,
    items,
    lookup,
    match_pattern,
    parse_int,
    sorted_entries,
    split_text,
    stringify,
    unique,
)

PROJECT_SCHEMAS = [2]
TOP_KEYS = [
    "schema",
    "name",
    "base_profile",
    "platform_profile",
    "identity",
    "system",
    "cpu",
    "clock_domains",
    "address_pools",
    "memories",
    "islands",
    "peripherals",
    "software",
    "simulation",
    "features",
    "preset_provenance",
]
PRESET_PROVENANCE_KEYS = ["schema", "name", "overlay_sha256", "sources"]
PRESET_SOURCE_KEYS = ["path", "sha256"]
IDENTITY_KEYS = ["chip_id", "soc_version"]
SYSTEM_KEYS = [
    "fabric_data_width",
    "fabric_id_width",
    "address_width",
    "address_policy",
    "default_cdc_policy",
]
POOL_KEYS = ["start", "end", "alignment", "reserved"]
RANGE_KEYS = ["start", "end"]
ISLAND_KEYS = ["protocol", "clock_domain", "address_pool", "cdc"]
PERIPHERAL_KEYS = [
    "type",
    "enabled",
    "island",
    "address",
    "aliases",
    "irq",
    "access",
    "size",
    "clock_domain",
    "protocol",
    "parameters",
    "provider_variant",
    "clock_bindings",
    "reset_bindings",
    "connections",
]
ALIAS_KEYS = ["name", "address", "access"]
CPU_KEYS = ["type", "provider", "clock_domain", "reset_vector", "parameters"]
CLOCK_DOMAIN_KEYS = ["clock_port", "reset_port", "reset_active"]
MEMORY_KEYS = [
    "type",
    "role",
    "size",
    "address",
    "clock_domain",
    "provider_variant",
    "access",
    "read_only",
    "cacheable",
    "parameters",
]
SOFTWARE_KEYS = [
    "profile",
    "workload",
    "xlen",
    "march",
    "mabi",
    "startup",
    "sources",
    "headers",
    "include_dirs",
    "image_base",
    "pass_mailbox",
    "stress_iterations",
    "stress_seed",
]
SOFTWARE_PROFILES = ["custom", "baremetal_selftest"]
SOFTWARE_WORKLOADS = ["register_only"]
MAILBOX_KEYS = ["memory", "offset", "value", "fail_value"]
SIMULATION_KEYS = [
    "timeout_cycles",
    "default_simulator",
    "seed",
    "clock_periods_ns",
    "clock_phases_ns",
    "reset_cycles",
    "master_expectations",
    "pin_connections",
]
FEATURE_KEYS = ["runtime_config"]
RUNTIME_CONFIG_KEYS = [
    "enabled",
    "base_address",
    "authorized_masters",
    "boot_regions",
    "timeout_cycles",
]
MASTER_EXPECTATION_KEYS = [
    "required",
    "min_accepted",
    "min_completed",
    "max_response_errors",
    "max_decerr",
]
ADDRESS_POLICIES = ["fixed", "auto", "preferred", "locked_auto"]
CDC_POLICIES = ["auto", "direct", "target_local"]
PROTOCOLS = ["axi4", "ahb_lite", "apb3", "apb4"]
SIZE_SUFFIXES = {"KiB": 1024, "MiB": 1024 * 1024, "GiB": 1024 * 1024 * 1024}


def validate(project):
    project = hash_(project, "project")
    schema = integer(project.get("schema"), "project.schema")
    if schema not in PROJECT_SCHEMAS:
        reject_input(
            f"project.schema must be one of {stringify(', '.join(map(stringify, PROJECT_SCHEMAS)))}"
        )
    return validate_project(project)


def validate_project(project):
    reject_unknown(project, TOP_KEYS, "project")
    name = identifier(project.get("name"), "project.name")
    base_profile = identifier(project.get("base_profile"), "project.base_profile")
    platform_profile = identifier(project.get("platform_profile"), "project.platform_profile")
    identity = validate_identity(project.get("identity"))
    system = validate_system(project.get("system", {}), keys_=SYSTEM_KEYS)
    cpu = validate_cpu(project.get("cpu"), system["address_width"])
    clock_domains = validate_clock_domains(project.get("clock_domains"))
    pools = validate_pools(project.get("address_pools", {}), system["address_width"])
    islands = validate_islands(project.get("islands", {}), pools)
    memories = validate_memories(project.get("memories"))
    validate_memory_ranges(memories, system["address_width"])
    peripherals = validate_peripherals(project.get("peripherals", {}), islands)
    software = validate_software(project.get("software"), cpu, memories)
    simulation = validate_simulation(project.get("simulation", {}), clock_domains)
    features = validate_features(project.get("features", {}))
    preset_provenance = None
    if "preset_provenance" in project:
        preset_provenance = validate_preset_provenance(project.get("preset_provenance"))
    validate_v2_domains(cpu, clock_domains, memories, islands, peripherals)
    validate_noncoherent_shared_memories(memories)
    if not peripherals:
        reject_input("project.peripherals must not be empty")
    names = list(memories.keys()) + list(peripherals.keys())
    if len(unique(names)) != len(names):
        reject_input("project memory and peripheral names overlap")
    result = {
        "schema": 2,
        "name": name,
        "base_profile": base_profile,
        "platform_profile": platform_profile,
        "identity": identity,
        "system": system,
        "cpu": cpu,
        "clock_domains": clock_domains,
        "address_pools": pools,
        "memories": memories,
        "islands": islands,
        "peripherals": peripherals,
        "software": software,
        "simulation": simulation,
        "features": features,
    }
    if has_value(preset_provenance):
        result["preset_provenance"] = preset_provenance
    return result


def validate_identity(value):
    value = hash_(value, "project.identity")
    reject_unknown(value, IDENTITY_KEYS, "project.identity")

    def parse_field(field):
        number = integer(lookup(value, field), f"project.identity.{field}")
        if not 0 <= number <= 4294967295:
            reject_input(f"project.identity.{field} must fit 32 bits")
        return [field, number]

    return dict(parse_field(field) for field in IDENTITY_KEYS)


def validate_features(value):
    value = hash_(value, "project.features")
    reject_unknown(value, FEATURE_KEYS, "project.features")
    runtime = hash_(value.get("runtime_config", {}), "project.features.runtime_config")
    reject_unknown(runtime, RUNTIME_CONFIG_KEYS, "project.features.runtime_config")
    enabled = runtime.get("enabled", False)
    if not isinstance(enabled, bool):
        reject_input("project.features.runtime_config.enabled must be boolean")
    if not has_value(enabled):
        return {"runtime_config": {"enabled": False}}
    base = integer(runtime.get("base_address"), "project.features.runtime_config.base_address")
    if not 0 <= base <= 4294967295:
        reject_input("project.features.runtime_config.base_address must fit 32 bits")
    masters = [
        identifier(master, "project.features.runtime_config.authorized_masters entry")
        for master in array(
            runtime.get("authorized_masters", ["core"]),
            "project.features.runtime_config.authorized_masters",
        )
    ]
    if not masters:
        reject_input("project.features.runtime_config.authorized_masters must not be empty")
    if unique(masters) != masters:
        reject_input("project.features.runtime_config.authorized_masters has duplicates")
    boot_regions = [
        identifier(region, "project.features.runtime_config.boot_regions entry")
        for region in array(
            runtime.get("boot_regions", []), "project.features.runtime_config.boot_regions"
        )
    ]
    if unique(boot_regions) != boot_regions:
        reject_input("project.features.runtime_config.boot_regions has duplicates")
    timeout = integer(
        runtime.get("timeout_cycles", 100000), "project.features.runtime_config.timeout_cycles"
    )
    if not 1 <= timeout <= 10000000:
        reject_input("project.features.runtime_config.timeout_cycles must be 1..10000000")
    return {
        "runtime_config": {
            "enabled": True,
            "base_address": base,
            "authorized_masters": masters,
            "boot_regions": boot_regions,
            "timeout_cycles": timeout,
        }
    }


def validate_preset_provenance(value):
    value = hash_(value, "project.preset_provenance")
    reject_unknown(value, PRESET_PROVENANCE_KEYS, "project.preset_provenance")
    if value.get("schema") != 1:
        reject_input("project.preset_provenance.schema must be 1")
    name = identifier(value.get("name"), "project.preset_provenance.name")
    digest = sha256(value.get("overlay_sha256"), "project.preset_provenance.overlay_sha256")

    def parse_source(entry, index):
        label = f"project.preset_provenance.sources[{index}]"
        entry = hash_(entry, label)
        reject_unknown(entry, PRESET_SOURCE_KEYS, label)
        path = stringify(entry.get("path"))
        if not (
            path.endswith(".yaml")
            and (not path.startswith("/"))
            and (".." not in split_text(path, "/"))
        ):
            reject_input(f"{label}.path must be repository-relative YAML")
        return {"path": path, "sha256": sha256(entry.get("sha256"), f"{label}.sha256")}

    sources = [
        parse_source(entry, index)
        for index, entry in enumerate(
            array(value.get("sources"), "project.preset_provenance.sources")
        )
    ]
    if not sources:
        reject_input("project.preset_provenance.sources must not be empty")
    if len(unique([entry.get("path") for entry in sources])) != len(sources):
        reject_input("project.preset_provenance.sources has duplicate paths")
    return {"schema": 1, "name": name, "overlay_sha256": digest, "sources": sources}


def sha256(value, label):
    text = stringify(value)
    if not match_pattern(text, re.compile("\\A[0-9a-f]{64}\\Z")):
        reject_input(f"{label} must be a lowercase SHA-256")
    return text


def validate_system(value, *, keys_):
    value = hash_(value, "project.system")
    reject_unknown(value, keys_, "project.system")
    data_width = integer(value.get("fabric_data_width", 64), "project.system.fabric_data_width")
    if data_width not in [32, 64]:
        reject_input("project.system.fabric_data_width must be 32 or 64")
    id_width = integer(value.get("fabric_id_width", 5), "project.system.fabric_id_width")
    if not 1 <= id_width <= 16:
        reject_input("project.system.fabric_id_width must be 1..16")
    address_width = integer(value.get("address_width", 32), "project.system.address_width")
    if address_width != 32:
        reject_input(
            "project.system.address_width must be 32 for the current typed-fabric providers"
        )
    address_policy = stringify(value.get("address_policy", "locked_auto"))
    if address_policy not in ADDRESS_POLICIES:
        reject_input(f"unsupported address policy {stringify(address_policy)}")
    cdc = stringify(value.get("default_cdc_policy", "auto"))
    if cdc not in CDC_POLICIES:
        reject_input(f"unsupported default CDC policy {stringify(cdc)}")
    result = {
        "fabric_data_width": data_width,
        "fabric_id_width": id_width,
        "address_width": address_width,
        "address_policy": address_policy,
        "default_cdc_policy": cdc,
    }
    return result


def validate_cpu(value, address_width):
    value = hash_(value, "project.cpu")
    reject_unknown(value, CPU_KEYS, "project.cpu")
    type_ = identifier(value.get("type"), "project.cpu.type")
    provider = identifier(value.get("provider"), "project.cpu.provider")
    clock_domain = identifier(value.get("clock_domain", "fabric"), "project.cpu.clock_domain")
    reset_vector = integer(value.get("reset_vector"), "project.cpu.reset_vector")
    if not (reset_vector >= 0 and reset_vector < 1 << address_width):
        reject_input("project.cpu.reset_vector is outside the address width")
    return {
        "type": type_,
        "provider": provider,
        "clock_domain": clock_domain,
        "reset_vector": reset_vector,
        "parameters": scalar_parameters(value.get("parameters", {}), "project.cpu.parameters"),
    }


def validate_clock_domains(value):
    value = hash_(value, "project.clock_domains")
    if not value:
        reject_input("project.clock_domains must not be empty")
    if len(value) > 8:
        reject_input("project.clock_domains supports at most eight static domains")

    def parse_domain(raw_name):
        name = identifier(raw_name, "clock domain name")
        domain = hash_(value[raw_name], f"clock domain {name}")
        reject_unknown(domain, CLOCK_DOMAIN_KEYS, f"clock domain {name}")
        active = stringify(domain.get("reset_active", "low"))
        if active not in ["low", "high"]:
            reject_input(f"clock domain {name}.reset_active must be low or high")
        return [
            name,
            {
                "clock_port": identifier(
                    domain.get("clock_port"), f"clock domain {name}.clock_port"
                ),
                "reset_port": identifier(
                    domain.get("reset_port"), f"clock domain {name}.reset_port"
                ),
                "reset_active": active,
            },
        ]

    domains = dict(parse_domain(raw_name) for raw_name in sorted(value))
    ports = flat_map_values(
        [domain["clock_port"], domain["reset_port"]] for domain in list(domains.values())
    )
    if len(unique(ports)) != len(ports):
        reject_input("project.clock_domains has duplicate clock/reset ports")
    if "fabric" not in domains:
        reject_input("project.clock_domains must define the fabric domain")
    return domains


def validate_memories(value):
    value = hash_(value, "project.memories")
    if not value:
        reject_input("project.memories must not be empty")

    def parse_memory(raw_name):
        name = identifier(raw_name, "memory name")
        memory = hash_(value[raw_name], f"memory {name}")
        reject_unknown(memory, MEMORY_KEYS, f"memory {name}")
        type_ = identifier(memory.get("type", "axi_sram"), f"memory {name}.type")
        role = stringify(memory.get("role", "data"))
        if role not in ["boot", "data"]:
            reject_input(f"memory {name}.role must be boot or data")
        variant = stringify(memory.get("provider_variant", "behavioral"))
        if variant not in ["behavioral", "external"]:
            reject_input(f"memory {name}.provider_variant is unsupported")
        read_only = memory.get("read_only", False)
        if not isinstance(read_only, bool):
            reject_input(f"memory {name}.read_only must be boolean")
        cacheable = memory.get("cacheable", True)
        if not isinstance(cacheable, bool):
            reject_input(f"memory {name}.cacheable must be boolean")
        access = [
            identifier(master, f"memory {name}.access entry")
            for master in array(memory.get("access", ["core"]), f"memory {name}.access")
        ]
        if not access:
            reject_input(f"memory {name}.access must not be empty")
        if len(unique(access)) != len(access):
            reject_input(f"memory {name}.access has duplicates")
        parameters = scalar_parameters(memory.get("parameters", {}), f"memory {name}.parameters")
        if "read_only" not in parameters:
            parameters["read_only"] = read_only
        return [
            name,
            {
                "type": type_,
                "role": role,
                "size": size(memory.get("size"), f"memory {name}.size"),
                "address": address_request(
                    memory.get("address", "locked_auto"), f"memory {name}.address"
                ),
                "clock_domain": identifier(
                    memory.get("clock_domain", "fabric"), f"memory {name}.clock_domain"
                ),
                "provider_variant": variant,
                "access": access,
                "cacheable": cacheable,
                "parameters": parameters,
            },
        ]

    memories = dict(parse_memory(raw_name) for raw_name in sorted(value))
    boots = filtered(memories, lambda _name, memory: memory["role"] == "boot")
    if len(boots) != 1:
        reject_input("project.memories requires exactly one boot memory")
    return memories


def validate_software(value, cpu, memories):
    value = hash_(value, "project.software")
    reject_unknown(value, SOFTWARE_KEYS, "project.software")
    profile = stringify(value.get("profile", "custom"))
    if profile not in SOFTWARE_PROFILES:
        reject_input(
            f"project.software.profile must be one of {stringify(', '.join(map(stringify, SOFTWARE_PROFILES)))}"
        )
    xlen = integer(value.get("xlen"), "project.software.xlen")
    if xlen not in [32, 64]:
        reject_input("project.software.xlen must be 32 or 64")
    if profile == "custom":
        if "workload" in value:
            reject_input("project.software.workload is only valid for baremetal_selftest profile")
        workload = "custom"
    else:
        workload = stringify(value.get("workload", "register_only"))
        if workload not in SOFTWARE_WORKLOADS:
            reject_input(
                f"project.software.workload must be one of {stringify(', '.join(map(stringify, SOFTWARE_WORKLOADS)))}"
            )
    startup = relative_source(value.get("startup"), "project.software.startup")
    sources = [
        relative_source(source, f"project.software.sources[{index}]")
        for index, source in enumerate(array(value.get("sources", []), "project.software.sources"))
    ]
    if profile == "custom" and (not sources):
        reject_input("project.software.sources must not be empty for custom profile")
    if profile == "baremetal_selftest" and bool(sources):
        reject_input("project.software.sources must be empty for baremetal_selftest profile")

    def parse_field_2(field):
        return unique(
            [
                relative_source(path, f"project.software.{field}[{index}]")
                for index, path in enumerate(
                    array(value.get(field, []), f"project.software.{field}")
                )
            ]
        )

    (headers, include_dirs) = [parse_field_2(field) for field in ["headers", "include_dirs"]]
    mailbox = validate_mailbox(value.get("pass_mailbox"), memories)
    stress_iterations = integer(
        value.get("stress_iterations", 0), "project.software.stress_iterations"
    )
    if not 0 <= stress_iterations <= 1000000:
        reject_input("project.software.stress_iterations must be 0..1000000")
    stress_seed = integer(value.get("stress_seed", 1), "project.software.stress_seed")
    if not 0 <= stress_seed <= 4294967295:
        reject_input("project.software.stress_seed must fit 32 bits")
    image_base = integer(
        value.get("image_base", cpu["reset_vector"]), "project.software.image_base"
    )
    boot = lookup(
        next(
            ((_name, memory) for (_name, memory) in items(memories) if memory["role"] == "boot"),
            None,
        ),
        -1,
    )
    address = boot["address"]
    if address["mode"] != "fixed":
        reject_input("boot memory address must be fixed in project schema 2")
    boot_start = address["value"]
    boot_end = boot_start + boot["size"]
    if not (
        boot_start <= cpu["reset_vector"] <= boot_end - 1
        and boot_start <= image_base <= boot_end - 1
    ):
        reject_input("CPU reset vector and software image base must be inside boot memory")
    return {
        "profile": profile,
        "workload": workload,
        "xlen": xlen,
        "march": nonempty_string(value.get("march"), "project.software.march"),
        "mabi": nonempty_string(value.get("mabi"), "project.software.mabi"),
        "startup": startup,
        "sources": sources,
        "headers": headers,
        "include_dirs": include_dirs,
        "image_base": image_base,
        "pass_mailbox": mailbox,
        "stress_iterations": stress_iterations,
        "stress_seed": stress_seed,
    }


def validate_mailbox(value, memories):
    value = hash_(value, "project.software.pass_mailbox")
    reject_unknown(value, MAILBOX_KEYS, "project.software.pass_mailbox")
    memory_name = identifier(value.get("memory"), "project.software.pass_mailbox.memory")
    memory = lookup(memories, memory_name)
    if not has_value(memory):
        reject_input(
            f"project.software.pass_mailbox references unknown memory {stringify(memory_name)}"
        )
    if memory["role"] != "data":
        reject_input("project.software.pass_mailbox memory must have role data")
    if has_value(dig(memory, "parameters", "read_only")):
        reject_input("project.software.pass_mailbox memory must be writable")
    offset = integer(value.get("offset"), "project.software.pass_mailbox.offset")
    if offset < 12:
        reject_input(
            "project.software.pass_mailbox.offset requires 12 preceding bytes for diagnostics"
        )
    if offset % 4 or offset + 4 > memory["size"]:
        reject_input("project.software.pass_mailbox offset must be 4-byte aligned and in range")
    pass_value = integer(value.get("value"), "project.software.pass_mailbox.value")
    fail_value = integer(
        value.get("fail_value", 3735929054), "project.software.pass_mailbox.fail_value"
    )
    if not all(0 <= entry <= 4294967295 for entry in [pass_value, fail_value]):
        reject_input("project.software.pass_mailbox values must fit 32 bits")
    if pass_value == fail_value:
        reject_input("project.software.pass_mailbox pass and fail values must differ")
    return {"memory": memory_name, "offset": offset, "value": pass_value, "fail_value": fail_value}


def validate_simulation(value, clock_domains):
    value = hash_(value, "project.simulation")
    reject_unknown(value, SIMULATION_KEYS, "project.simulation")
    timeout = integer(value.get("timeout_cycles", 200000), "project.simulation.timeout_cycles")
    if not timeout > 0:
        reject_input("project.simulation.timeout_cycles must be positive")
    simulator = stringify(value.get("default_simulator", "verilator"))
    if simulator not in ["verilator", "xsim"]:
        reject_input("project.simulation.default_simulator must be verilator or xsim")
    seed = integer(value.get("seed", 1), "project.simulation.seed")
    if not 0 <= seed <= 4294967295:
        reject_input("project.simulation.seed must fit 32 bits")
    ordered_domains = sorted(
        clock_domains.keys(), key=lambda name: [0 if name == "fabric" else 1, name]
    )
    default_periods = as_dict(
        [
            [name, [10, 14, 22, 26, 34, 38, 46, 58][index] if index < 8 else 58 + (index - 7) * 6]
            for index, name in enumerate(ordered_domains)
        ]
    )
    periods = simulation_domain_map(
        value.get("clock_periods_ns", default_periods),
        clock_domains,
        "project.simulation.clock_periods_ns",
        minimum=2,
    )
    for domain, period in items(periods):
        if period % 2 != 0:
            reject_input(f"project.simulation.clock_periods_ns.{domain} must be even")
    phases = simulation_domain_map(
        value.get("clock_phases_ns", dict.fromkeys(list(clock_domains.keys()), 0)),
        clock_domains,
        "project.simulation.clock_phases_ns",
        minimum=0,
    )
    for domain, phase in items(phases):
        if not phase < periods[domain]:
            reject_input(
                f"project.simulation.clock_phases_ns.{domain} must be less than its period"
            )
    reset_cycles = integer(value.get("reset_cycles", 12), "project.simulation.reset_cycles")
    if not reset_cycles > 0:
        reject_input("project.simulation.reset_cycles must be positive")
    expectations = validate_master_expectations(value.get("master_expectations", {}))
    if not expectations.get("core"):
        expectations["core"] = {
            "required": True,
            "min_accepted": 1,
            "min_completed": 1,
            "max_response_errors": 0,
            "max_decerr": 0,
        }
    return {
        "timeout_cycles": timeout,
        "default_simulator": simulator,
        "seed": seed,
        "clock_periods_ns": periods,
        "clock_phases_ns": phases,
        "reset_cycles": reset_cycles,
        "master_expectations": as_dict(sorted_entries(expectations)),
        "pin_connections": validate_pin_connections(value.get("pin_connections", [])),
    }


def validate_pin_connections(value):
    if not isinstance(value, list):
        reject_input("project.simulation.pin_connections must be an array")

    def parse_connection(connection, index):
        path = f"project.simulation.pin_connections[{index}]"
        connection = hash_(connection, path)
        reject_unknown(connection, ["from", "to", "enable"], path)
        for key in ["from", "to"]:
            if key not in connection:
                reject_input(f"{path} missing {key}")
        return {key: identifier(port, f"{path}.{key}") for (key, port) in items(connection)}

    connections = [parse_connection(connection, index) for index, connection in enumerate(value)]
    destinations = [connection["to"] for connection in connections]
    if unique(destinations) != destinations:
        reject_input("project.simulation.pin_connections has duplicate destinations")
    return connections


def validate_master_expectations(value):
    value = hash_(value, "project.simulation.master_expectations")

    def parse_validate_master_expectation(name, expectation):
        master = identifier(name, "project.simulation.master_expectations master")
        path = f"project.simulation.master_expectations.{stringify(master)}"
        expectation = hash_(expectation, path)
        reject_unknown(expectation, MASTER_EXPECTATION_KEYS, path)
        required = boolean(expectation.get("required", False), f"{path}.required")
        accepted = integer(
            expectation.get("min_accepted", 1 if has_value(required) else 0), f"{path}.min_accepted"
        )
        completed = integer(expectation.get("min_completed", accepted), f"{path}.min_completed")
        response_errors = integer(
            expectation.get("max_response_errors", 0), f"{path}.max_response_errors"
        )
        decerr = integer(expectation.get("max_decerr", 0), f"{path}.max_decerr")
        if not all(
            0 <= entry <= 4294967295 for entry in [accepted, completed, response_errors, decerr]
        ):
            reject_input(f"{path} minima must fit 32 bits")
        if completed > accepted:
            reject_input(f"{path}.min_completed cannot exceed min_accepted")
        if required and (accepted == 0 or completed == 0):
            reject_input(
                f"{path} required master must accept and complete at least one transaction"
            )
        return [
            master,
            {
                "required": required,
                "min_accepted": accepted,
                "min_completed": completed,
                "max_response_errors": response_errors,
                "max_decerr": decerr,
            },
        ]

    return dict(
        parse_validate_master_expectation(name, expectation) for (name, expectation) in items(value)
    )


def simulation_domain_map(value, clock_domains, label, *, minimum):
    value = hash_(value, label)
    unknown = difference(
        [stringify(element) for element in list(value.keys())], list(clock_domains.keys())
    )
    if unknown:
        reject_input(f"{label} references unknown clock domain {stringify(lookup(unknown, 0))}")
    missing = difference(
        list(clock_domains.keys()), [stringify(element) for element in list(value.keys())]
    )
    if missing:
        reject_input(f"{label} is missing clock domain {stringify(lookup(missing, 0))}")

    def build_domain(domain):
        if domain in value:
            raw = value[domain]
        else:
            raw = value[domain]
        number = integer(raw, f"{label}.{domain}")
        if not number >= minimum:
            reject_input(f"{label}.{domain} must be at least {stringify(minimum)}")
        return [domain, number]

    return dict(build_domain(domain) for domain in sorted(clock_domains))


def validate_v2_domains(cpu, clock_domains, memories, islands, peripherals):
    references = [[f"CPU {stringify(cpu.get('type'))}", cpu["clock_domain"]]]
    for name, memory in items(memories):
        references.append([f"memory {name}", memory["clock_domain"]])
    for name, island in items(islands):
        references.append([f"island {name}", island["clock_domain"]])
    for name, peripheral in items(peripherals):
        if "clock_domain" in peripheral:
            references.append([f"peripheral {name}", peripheral["clock_domain"]])
    for owner, domain in items(references):
        if domain not in clock_domains:
            reject_input(f"{stringify(owner)} references unknown clock domain {domain}")
    return references


def validate_noncoherent_shared_memories(memories):
    for name, memory in items(memories):
        non_cpu_masters = [master for master in memory["access"] if master != "core"]
        if not non_cpu_masters or memory["cacheable"] is False:
            continue
        reject_input(
            f"memory {name} is cacheable but shared with non-coherent masters: {stringify(','.join(map(stringify, sorted_entries(non_cpu_masters))))}"
        )
    return memories


def validate_memory_ranges(memories, address_width):
    limit = 1 << address_width
    for name, memory in items(memories):
        address = memory["address"]
        if "value" not in address:
            continue
        start_address = address["value"]
        end_address = start_address + memory["size"]
        if not (
            start_address >= 0
            and start_address < limit
            and (end_address > start_address)
            and (end_address <= limit)
        ):
            reject_input(f"memory {name} exceeds {address_width}-bit address space")
    return memories


def validate_pools(value, address_width):
    value = hash_(value, "project.address_pools")
    limit = 1 << address_width

    def parse_validate_pool(raw_name):
        name = identifier(raw_name, "address pool name")
        pool = hash_(value[raw_name], f"address pool {name}")
        reject_unknown(pool, POOL_KEYS, f"address pool {name}")
        start_address = integer(pool.get("start"), f"address pool {name}.start")
        end_address = integer(pool.get("end"), f"address pool {name}.end")
        alignment = size(pool.get("alignment", 1), f"address pool {name}.alignment")
        if not (start_address >= 0 and start_address < end_address and (end_address <= limit)):
            reject_input(f"address pool {name} has invalid range")
        if not power_of_two_ok(alignment):
            reject_input(f"address pool {name}.alignment must be a power of two")

        def parse_reserved(entry, index):
            entry = hash_(entry, f"address pool {name}.reserved[{index}]")
            reject_unknown(entry, RANGE_KEYS, f"address pool {name}.reserved[{index}]")
            range_start = integer(
                entry.get("start"), f"address pool {name}.reserved[{index}].start"
            )
            range_end = integer(entry.get("end"), f"address pool {name}.reserved[{index}].end")
            if not (
                range_start >= start_address
                and range_start < range_end
                and (range_end <= end_address)
            ):
                reject_input(f"address pool {name}.reserved[{index}] has invalid range")
            return {"start": range_start, "end": range_end}

        reserved = [
            parse_reserved(entry, index)
            for index, entry in enumerate(
                array(pool.get("reserved", []), f"address pool {name}.reserved")
            )
        ]
        return [
            name,
            {
                "start": start_address,
                "end": end_address,
                "alignment": alignment,
                "reserved": reserved,
            },
        ]

    return dict(parse_validate_pool(raw_name) for raw_name in sorted(value))


def validate_islands(value, pools):
    value = hash_(value, "project.islands")

    def parse_validate_island(raw_name):
        name = identifier(raw_name, "island name")
        island = hash_(value[raw_name], f"island {name}")
        reject_unknown(island, ISLAND_KEYS, f"island {name}")
        protocol = stringify(island.get("protocol", "apb4"))
        if protocol not in ["apb3", "apb4"]:
            reject_input(f"island {name}.protocol must be apb3 or apb4")
        clock_domain = identifier(island.get("clock_domain", "apb"), f"island {name}.clock_domain")
        address_pool = identifier(
            island.get("address_pool", "peripheral"), f"island {name}.address_pool"
        )
        if bool(pools) and address_pool not in pools:
            reject_input(f"island {name} references unknown address pool {stringify(address_pool)}")
        cdc = stringify(island.get("cdc", "auto"))
        if cdc not in CDC_POLICIES:
            reject_input(f"island {name}.cdc is unsupported")
        return [
            name,
            {
                "protocol": protocol,
                "clock_domain": clock_domain,
                "address_pool": address_pool,
                "cdc": cdc,
            },
        ]

    return dict(parse_validate_island(raw_name) for raw_name in sorted(value))


def validate_peripherals(value, islands):
    value = hash_(value, "project.peripherals")

    def parse_validate_peripheral(raw_name):
        name = identifier(raw_name, "peripheral name")
        peripheral = hash_(value[raw_name], f"peripheral {name}")
        reject_unknown(peripheral, PERIPHERAL_KEYS, f"peripheral {name}")
        type_ = identifier(peripheral.get("type"), f"peripheral {name}.type")
        enabled = peripheral.get("enabled", True)
        if not isinstance(enabled, bool):
            reject_input(f"peripheral {name}.enabled must be boolean")
        island = peripheral.get("island") and identifier(
            peripheral.get("island"), f"peripheral {name}.island"
        )
        if island and bool(islands) and (island not in islands):
            reject_input(f"peripheral {name} references unknown island {stringify(island)}")
        address = address_request(peripheral.get("address", "auto"), f"peripheral {name}.address")
        irq = irq_request(peripheral.get("irq", "auto"), f"peripheral {name}.irq")
        access = [
            identifier(master, f"peripheral {name}.access entry")
            for master in array(peripheral.get("access", ["core"]), f"peripheral {name}.access")
        ]
        if not access:
            reject_input(f"peripheral {name}.access must not be empty")
        if len(unique(access)) != len(access):
            reject_input(f"peripheral {name}.access has duplicates")
        result = {
            "type": type_,
            "enabled": enabled,
            "address": address,
            "irq": irq,
            "access": access,
        }
        aliases = validate_aliases(peripheral.get("aliases", []), name, access)
        if aliases:
            result["aliases"] = aliases
        if has_value(island):
            result["island"] = island
        if "size" in peripheral:
            result["size"] = size(peripheral.get("size"), f"peripheral {name}.size")
        if "clock_domain" in peripheral:
            result["clock_domain"] = identifier(
                peripheral.get("clock_domain"), f"peripheral {name}.clock_domain"
            )
        if "protocol" in peripheral:
            protocol = stringify(peripheral.get("protocol"))
            if protocol not in PROTOCOLS:
                reject_input(f"peripheral {name}.protocol is unsupported")
            result["protocol"] = protocol
        if "provider_variant" in peripheral:
            result["provider_variant"] = identifier(
                peripheral.get("provider_variant"), f"peripheral {name}.provider_variant"
            )
        result["parameters"] = scalar_parameters(
            peripheral.get("parameters", {}), f"peripheral {name}.parameters"
        )
        clock_bindings = role_bindings(
            peripheral.get("clock_bindings", {}), f"peripheral {name}.clock_bindings"
        )
        reset_bindings = role_bindings(
            peripheral.get("reset_bindings", {}), f"peripheral {name}.reset_bindings"
        )
        connections = connection_bindings(
            peripheral.get("connections", {}), f"peripheral {name}.connections"
        )
        if clock_bindings:
            result["clock_bindings"] = clock_bindings
        if reset_bindings:
            result["reset_bindings"] = reset_bindings
        if connections:
            result["connections"] = connections
        return [name, result]

    return dict(parse_validate_peripheral(raw_name) for raw_name in sorted(value))


def validate_aliases(value, peripheral_name, default_access):

    def parse_alias(raw, index):
        label = f"peripheral {stringify(peripheral_name)}.aliases[{index}]"
        entry = hash_(raw, label)
        reject_unknown(entry, ALIAS_KEYS, label)
        if "name" not in entry:
            reject_input(f"{label} is missing name")
        if "address" not in entry:
            reject_input(f"{label} is missing address")
        name = identifier(entry.get("name"), f"{label}.name")
        if name == peripheral_name:
            reject_input(f"{label}.name must differ from its peripheral")
        access = [
            identifier(master, f"{label}.access entry")
            for master in array(entry.get("access", default_access), f"{label}.access")
        ]
        if not access:
            reject_input(f"{label}.access must not be empty")
        if len(unique(access)) != len(access):
            reject_input(f"{label}.access has duplicates")
        return {
            "name": name,
            "address": address_request(entry.get("address"), f"{label}.address"),
            "access": access,
        }

    aliases = [
        parse_alias(raw, index)
        for index, raw in enumerate(
            array(value, f"peripheral {stringify(peripheral_name)}.aliases")
        )
    ]
    names = [entry["name"] for entry in aliases]
    if len(unique(names)) != len(names):
        reject_input(f"peripheral {stringify(peripheral_name)}.aliases has duplicate names")
    return aliases


def address_request(value, label):
    if type(value) is int and value >= 0:
        return {"mode": "fixed", "value": value}
    text = stringify(value)
    if text in ["auto", "locked_auto"]:
        return {"mode": text}
    match = find_match(text, re.compile("\\A(fixed|preferred):(0[xX][0-9a-fA-F]+|[0-9]+)\\Z"))
    if not has_value(match):
        reject_input(f"{label} must be auto, locked_auto, fixed:ADDRESS or preferred:ADDRESS")
    return {"mode": lookup(match, 1), "value": integer(lookup(match, 2), label)}


def irq_request(value, label):
    if type(value) is int and value > 0:
        return {"mode": "fixed", "value": value}
    text = stringify(value)
    if text in ["auto", "none"]:
        return {"mode": text}
    match = find_match(text, re.compile("\\Afixed:([1-9][0-9]*|0[xX][0-9a-fA-F]+)\\Z"))
    if not has_value(match):
        reject_input(f"{label} must be auto, none or fixed:SOURCE")
    source = integer(lookup(match, 1), label)
    if not source > 0:
        reject_input(f"{label} source must be positive")
    return {"mode": "fixed", "value": source}


def scalar_parameters(value, label):
    value = hash_(value, label)

    def build_key(key):
        name = identifier(key, f"{label} key")
        entry = value[key]
        if not (isinstance(entry, str) or type(entry) is int or entry is True or (entry is False)):
            reject_input(f"{label}.{name} must be scalar")
        return [name, entry]

    return dict(build_key(key) for key in sorted(value))


def role_bindings(value, label):
    value = hash_(value, label)

    def build_key_2(key):
        role = identifier(key, f"{label} role")
        return [role, identifier(value[key], f"{label}.{stringify(role)}")]

    return dict(build_key_2(key) for key in sorted(value))


def connection_bindings(value, label):
    value = hash_(value, label)

    def build_key_3(key):
        endpoint = identifier(key, f"{label} endpoint")
        peer = stringify(value[key])
        if not match_pattern(
            peer, re.compile("\\A[a-zA-Z][a-zA-Z0-9_]*\\.[a-zA-Z][a-zA-Z0-9_]*\\Z")
        ):
            reject_input(f"{label}.{stringify(endpoint)} must be INSTANCE.ENDPOINT")
        return [endpoint, peer]

    return dict(build_key_3(key) for key in sorted(value))


def relative_source(value, label):
    source = nonempty_string(value, label)
    components = split_text(source, "/")
    if source.startswith("/") or ".." in components:
        reject_input(f"{label} must be a repository-relative path")
    return source


def nonempty_string(value, label):
    if not (isinstance(value, str) and bool(value)):
        reject_input(f"{label} must be a non-empty string")
    return value


def size(value, label):
    if type(value) is int and value > 0:
        return value
    match = find_match(stringify(value), re.compile("\\A([1-9][0-9]*)(KiB|MiB|GiB)\\Z"))
    if has_value(match):
        return int(lookup(match, 1) or 0) * SIZE_SUFFIXES[lookup(match, 2)]
    parsed = integer(value, label)
    if not parsed > 0:
        reject_input(f"{label} must be positive")
    return parsed


def reject_unknown(value, allowed, label):
    unknown = difference([stringify(element) for element in list(value.keys())], allowed)
    if unknown:
        return reject_input(
            f"{label} has unknown fields: {stringify(', '.join(map(stringify, sorted_entries(unknown))))}"
        )


def identifier(value, label):
    name = stringify(value)
    if not match_pattern(name, re.compile("\\A[a-zA-Z][a-zA-Z0-9_]*\\Z")):
        reject_input(f"{label} must be an identifier")
    return name


def integer(value, label):
    try:
        if type(value) is int:
            return value
        return parse_int(stringify(value), 0)
    except (ValueError, TypeError):
        return reject_input(f"{label} must be an integer")


def boolean(value, label):
    if not isinstance(value, bool):
        reject_input(f"{label} must be boolean")
    return value


def hash_(value, label):
    if not isinstance(value, dict):
        reject_input(f"{label} must be a map")
    return value


def array(value, label):
    if not isinstance(value, list):
        reject_input(f"{label} must be an array")
    return value


def power_of_two_ok(value):
    return value > 0 and intersection(value, value - 1) == 0


def reject_input(message):
    raise diagnostics.Error(message, code="SOCGEN-E423", context="project schema")
