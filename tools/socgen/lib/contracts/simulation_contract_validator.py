import copy
import os
import re
from pathlib import Path

import socgen.lib.diagnostics as diagnostics
from socgen.lib.support import (
    difference,
    dig,
    enumerate_values,
    freeze,
    has_value,
    items,
    lookup,
    match_pattern,
    read_yaml_text,
    realpath,
    sorted_entries,
    stringify,
)


class Error(diagnostics.Error):
    def __init__(self, message, *, context="simulation contract", hint=None):
        super().__init__(
            message,
            code="SOCGEN-E610",
            context=context,
            hint=hint or "regenerate the project from a valid schema-2 configuration",
        )


SCHEMA = 2
IDENTIFIER = re.compile("\\A[a-zA-Z_][a-zA-Z0-9_]*\\Z")
PATH = re.compile("\\A[a-zA-Z0-9_./-]+\\Z")
DEFAULT_POLICIES = ["idle_low", "idle_high", "clock_100ns", "reset_vector"]


def validate(contract, *, ir=None, output_root=None, locked_outputs=None):
    try:
        exact_hash(
            contract,
            "contract",
            [
                "schema",
                "config",
                "project_schema",
                "design",
                "firmware",
                "clocks",
                "resets",
                "external_ports",
                "memories",
                "master_expectations",
                "observers",
                "run",
                "result",
            ],
            ["pin_connections"],
        )
        integer(contract.get("schema"), "schema", minimum=SCHEMA, maximum=SCHEMA)
        integer(contract.get("project_schema"), "project_schema", minimum=2, maximum=2)
        identifier(contract.get("config"), "config")
        validate_design(contract["design"])
        validate_firmware(contract["firmware"])
        clocks = validate_clocks(contract["clocks"])
        validate_resets(contract["resets"], clocks)
        validate_external_ports(contract["external_ports"])
        validate_pin_connections(contract.get("pin_connections", []), contract["external_ports"])
        memories = validate_memories(contract["memories"], clocks)
        validate_master_expectations(contract["master_expectations"])
        validate_observers(contract["observers"], memories, contract["external_ports"])
        validate_run(contract["run"], clocks)
        validate_result(contract["result"], dig(contract, "observers", "mailbox"))
        if has_value(ir):
            validate_ir(contract, ir)
        if output_root or locked_outputs:
            validate_output(contract, output_root, locked_outputs)
        return freeze(deep_copy(contract))
    except KeyError as error:
        return fail_contract(f"missing required field {stringify(error.args[0])}")


def validate_design(value):
    exact_hash(
        value, "design", ["top_module", "simulation_top_module", "simulation_file", "filelists"]
    )
    identifier(value.get("top_module"), "design.top_module")
    identifier(value.get("simulation_top_module"), "design.simulation_top_module")
    relative_path(value.get("simulation_file"), "design.simulation_file")
    filelists = value.get("filelists")
    exact_hash(filelists, "design.filelists", ["design", "verilator", "xsim"])
    for name, path in items(filelists):
        relative_path(path, f"design.filelists.{name}", suffix=".f")
    return filelists


def validate_firmware(value):
    exact_hash(value, "firmware", ["build_contract", "memory_define", "boot_target", "image_base"])
    relative_path(value.get("build_contract"), "firmware.build_contract", suffix=".yaml")
    identifier(value.get("memory_define"), "firmware.memory_define")
    identifier(value.get("boot_target"), "firmware.boot_target")
    return integer(value.get("image_base"), "firmware.image_base", minimum=0, maximum=4294967295)


def validate_clocks(values_):
    nonempty_array(values_, "clocks")

    def parse_domain(clock, index):
        path = f"clocks[{index}]"
        exact_hash(clock, path, ["domain", "port", "period_ns", "phase_ns"])
        identifier(clock.get("domain"), f"{path}.domain")
        identifier(clock.get("port"), f"{path}.port")
        integer(clock.get("period_ns"), f"{path}.period_ns", minimum=2)
        integer(
            clock.get("phase_ns"), f"{path}.phase_ns", minimum=0, maximum=clock["period_ns"] - 1
        )
        return clock.get("domain")

    domains = [parse_domain(clock, index) for (clock, index) in enumerate_values(values_)]
    unique(domains, "clock domains")
    unique([clock.get("port") for clock in values_], "clock ports")
    return domains


def validate_resets(values_, clock_domains):
    nonempty_array(values_, "resets")

    def parse_domain_2(reset, index):
        path = f"resets[{index}]"
        exact_hash(reset, path, ["domain", "port", "active", "release_after_reference_cycles"])
        identifier(reset.get("domain"), f"{path}.domain")
        identifier(reset.get("port"), f"{path}.port")
        enum(reset.get("active"), f"{path}.active", ["low", "high"])
        integer(
            reset.get("release_after_reference_cycles"),
            f"{path}.release_after_reference_cycles",
            minimum=1,
        )
        return reset.get("domain")

    domains = [parse_domain_2(reset, index) for (reset, index) in enumerate_values(values_)]
    unique(domains, "reset domains")
    unique([reset.get("port") for reset in values_], "reset ports")
    if sorted_entries(domains) != sorted_entries(clock_domains):
        return fail_contract("clock and reset domain sets differ")


def validate_external_ports(values_):
    array(values_, "external_ports")

    def parse_name(port, index):
        path = f"external_ports[{index}]"
        exact_hash(
            port, path, ["name", "direction", "width"], ["owners", "required", "default_policy"]
        )
        identifier(port.get("name"), f"{path}.name")
        enum(port.get("direction"), f"{path}.direction", ["input", "output"])
        integer(port.get("width"), f"{path}.width", minimum=1)
        if "required" in port:
            boolean(port.get("required"), f"{path}.required")
        if "owners" in port:
            array(port.get("owners"), f"{path}.owners")
            for owner in port.get("owners"):
                identifier(owner, f"{path}.owners")
            unique(port.get("owners"), f"{path}.owners")
        if port.get("direction") == "input" and port.get("required", False):
            enum(port.get("default_policy"), f"{path}.default_policy", DEFAULT_POLICIES)
        elif "default_policy" in port:
            enum(port.get("default_policy"), f"{path}.default_policy", DEFAULT_POLICIES)
        return port.get("name")

    names = [parse_name(port, index) for (port, index) in enumerate_values(values_)]
    return unique(names, "external port names")


def validate_pin_connections(values_, external_ports):
    array(values_, "pin_connections")
    ports = {port["name"]: port for port in external_ports}

    def parse_destination(connection, index):
        path = f"pin_connections[{index}]"
        exact_hash(connection, path, ["from", "to"], ["enable"])
        for key, name in items(connection):
            identifier(name, f"{path}.{key}")
            port = lookup(ports, name)
            if key == "to":
                direction = "input"
            else:
                direction = "output"
            if not (port and port.get("direction") == direction):
                fail_contract(f"{path}.{key} must name a declared {stringify(direction)}")
        width = ports[connection["to"]]["width"]
        if ports[connection["from"]]["width"] != width:
            fail_contract(f"{path} source and destination widths differ")
        if "enable" in connection:
            if ports[connection["enable"]]["width"] not in [1, width]:
                fail_contract(f"{path}.enable width must be 1 or {width}")
        return connection["to"]

    destinations = [
        parse_destination(connection, index) for (connection, index) in enumerate_values(values_)
    ]
    return unique(destinations, "pin connection destinations")


def validate_memories(values_, clock_domains):
    nonempty_array(values_, "memories")

    def parse_target(memory, index):
        path = f"memories[{index}]"
        exact_hash(
            memory,
            path,
            [
                "target",
                "role",
                "size",
                "clock_domain",
                "protocol",
                "address_width",
                "data_width",
                "id_width",
                "init",
                "provider_variant",
            ],
        )
        identifier(memory.get("target"), f"{path}.target")
        enum(memory.get("role"), f"{path}.role", ["boot", "data", "auxiliary"])
        integer(memory.get("size"), f"{path}.size", minimum=4)
        enum(memory.get("clock_domain"), f"{path}.clock_domain", clock_domains)
        enum(memory.get("protocol"), f"{path}.protocol", ["axi4"])
        integer(memory.get("address_width"), f"{path}.address_width", minimum=1, maximum=64)
        data_width = integer(
            memory.get("data_width"), f"{path}.data_width", minimum=8, maximum=1024
        )
        if data_width % 8 != 0:
            fail_contract(f"{path}.data_width must be byte aligned")
        integer(memory.get("id_width"), f"{path}.id_width", minimum=1, maximum=32)
        enum(memory.get("init"), f"{path}.init", ["firmware", "zero"])
        enum(memory.get("provider_variant"), f"{path}.provider_variant", ["behavioral", "external"])
        if memory.get("role") == "boot" and memory.get("init") != "firmware":
            fail_contract(f"{path} boot memory must use firmware init")
        if memory.get("role") != "boot" and memory.get("init") == "firmware":
            fail_contract(f"{path} non-boot memory cannot use firmware init")
        return memory.get("target")

    targets = [parse_target(memory, index) for (memory, index) in enumerate_values(values_)]
    unique(targets, "memory targets")
    boots = sum(memory.get("role") == "boot" for memory in values_)
    if boots != 1:
        fail_contract("simulation contract requires exactly one boot memory")
    return {memory.get("target"): memory for memory in values_}


def validate_observers(value, memories, external_ports):
    exact_hash(value, "observers", ["console", "interrupts", "mailbox", "drain_targets"])
    console = value.get("console")
    exact_hash(console, "observers.console", ["instance", "tx_port"])
    identifier(console.get("instance"), "observers.console.instance")
    identifier(console.get("tx_port"), "observers.console.tx_port")
    tx = next((port for port in external_ports if port.get("name") == console.get("tx_port")), None)
    if not (tx and tx.get("direction") == "output"):
        fail_contract("console tx_port is not a declared output")
    interrupts = value.get("interrupts")
    exact_hash(interrupts, "observers.interrupts", ["external", "software", "timer"])
    for role, interrupt in items(interrupts):
        path = f"observers.interrupts.{stringify(role)}"
        exact_hash(interrupt, path, ["signal", "endpoint", "signal_kind", "sources"])
        identifier(interrupt.get("signal"), f"{path}.signal")
        endpoint(interrupt.get("endpoint"), f"{path}.endpoint")
        enum(interrupt.get("signal_kind"), f"{path}.signal_kind", ["level", "pulse"])
        array(interrupt.get("sources"), f"{path}.sources")
        for source in interrupt.get("sources"):
            integer(source, f"{path}.sources", minimum=1)
        unique(interrupt.get("sources"), f"{path}.sources")
    mailbox = value.get("mailbox")
    exact_hash(
        mailbox,
        "observers.mailbox",
        [
            "memory",
            "target",
            "offset",
            "stage_offset",
            "expected_offset",
            "got_offset",
            "pass_value",
            "fail_value",
        ],
    )
    identifier(mailbox.get("memory"), "observers.mailbox.memory")
    target = identifier(mailbox.get("target"), "observers.mailbox.target")
    memory = lookup(memories, target)
    if not has_value(memory):
        fail_contract(f"mailbox target {stringify(target)} is not a simulation memory")
    for name in ["offset", "stage_offset", "expected_offset", "got_offset"]:
        offset = integer(lookup(mailbox, name), f"observers.mailbox.{name}", minimum=0)
        if offset % 4 != 0:
            fail_contract(f"observers.mailbox.{name} must be 4-byte aligned")
        if not offset + 4 <= memory.get("size"):
            fail_contract(f"observers.mailbox.{name} is outside {stringify(target)}")
    if (
        len(
            set(
                [
                    lookup(mailbox, name)
                    for name in ["offset", "stage_offset", "expected_offset", "got_offset"]
                ]
            )
        )
        != 4
    ):
        fail_contract("mailbox diagnostic offsets must be distinct")
    for name in ["pass_value", "fail_value"]:
        integer(lookup(mailbox, name), f"observers.mailbox.{name}", minimum=0, maximum=4294967295)
    if mailbox.get("pass_value") == mailbox.get("fail_value"):
        fail_contract("mailbox PASS and FAIL values must differ")
    drains = value.get("drain_targets")
    array(drains, "observers.drain_targets")
    for target_name in drains:
        identifier(target_name, "observers.drain_targets")
    unique(drains, "drain targets")
    if sorted_entries(drains) != sorted(memories):
        return fail_contract("drain targets must cover every simulation memory")


def validate_master_expectations(values_):
    nonempty_array(values_, "master_expectations")
    names = []
    indices = []
    for expectation, array_index in enumerate_values(values_):
        path = f"master_expectations[{stringify(array_index)}]"
        exact_hash(
            expectation,
            path,
            [
                "name",
                "index",
                "required",
                "min_accepted",
                "min_completed",
                "max_response_errors",
                "max_decerr",
            ],
        )
        names.append(identifier(expectation.get("name"), f"{path}.name"))
        indices.append(integer(expectation.get("index"), f"{path}.index", minimum=0))
        boolean(expectation.get("required"), f"{path}.required")
        accepted = integer(
            expectation.get("min_accepted"), f"{path}.min_accepted", minimum=0, maximum=4294967295
        )
        completed = integer(
            expectation.get("min_completed"), f"{path}.min_completed", minimum=0, maximum=4294967295
        )
        integer(
            expectation.get("max_response_errors"),
            f"{path}.max_response_errors",
            minimum=0,
            maximum=4294967295,
        )
        integer(expectation.get("max_decerr"), f"{path}.max_decerr", minimum=0, maximum=4294967295)
        if completed > accepted:
            fail_contract(f"{path}.min_completed cannot exceed min_accepted")
        if expectation.get("required") and (accepted == 0 or completed == 0):
            fail_contract(
                f"{path} required master must accept and complete at least one transaction"
            )
    unique(names, "master expectation names")
    unique(indices, "master expectation indices")
    if sorted_entries(indices) != list(range(0, len(indices))):
        return fail_contract("master expectation indices must be contiguous from zero")


def validate_run(value, clock_domains):
    exact_hash(
        value,
        "run",
        [
            "mode",
            "error_response",
            "default_simulator",
            "seed",
            "timeout_cycles",
            "reference_clock_domain",
            "require_special_activity",
        ],
    )
    enum(value.get("mode"), "run.mode", ["firmware_boot", "external_axi"])
    enum(
        value.get("error_response"),
        "run.error_response",
        ["precise_load_access_fault", "recoverable_bus_error", "fail_closed"],
    )
    if (
        value.get("mode") == "external_axi"
        and value.get("error_response") != "recoverable_bus_error"
    ):
        fail_contract("external_axi run mode requires recoverable_bus_error capability")
    enum(value.get("default_simulator"), "run.default_simulator", ["verilator", "xsim"])
    integer(value.get("seed"), "run.seed", minimum=0, maximum=4294967295)
    integer(value.get("timeout_cycles"), "run.timeout_cycles", minimum=1)
    enum(value.get("reference_clock_domain"), "run.reference_clock_domain", clock_domains)
    return boolean(value.get("require_special_activity"), "run.require_special_activity")


def validate_result(value, mailbox):
    exact_hash(value, "result", ["pass_marker", "fail_marker", "pass_value", "fail_value"])
    for name in ["pass_marker", "fail_marker"]:
        identifier(lookup(value, name), f"result.{name}")
    if value.get("pass_marker") == value.get("fail_marker"):
        fail_contract("result PASS and FAIL markers must differ")
    for name in ["pass_value", "fail_value"]:
        integer(lookup(value, name), f"result.{name}", minimum=0, maximum=4294967295)
        if lookup(value, name) != lookup(mailbox, name):
            fail_contract(f"result.{name} differs from mailbox")
    return ["pass_value", "fail_value"]


def validate_ir(contract, ir):
    try:
        hash_(ir, "resolved IR")
        if contract.get("config") != ir.get("config"):
            fail_contract("contract config differs from resolved IR")
        simulation = dig(ir, "source_contract", "project_resolution", "simulation_contract")
        if has_value(simulation):
            if contract.get("pin_connections", []) != simulation.get("pin_connections", []):
                fail_contract("pin connections differ from resolved IR")
        targets = {target["name"]: target for target in ir["targets"]}
        masters = sorted_entries(ir["masters"], key=lambda master: master["index"])
        expected_masters = sorted_entries(
            contract["master_expectations"], key=lambda entry: entry["index"]
        )
        if [entry["name"] for entry in expected_masters] != [master["name"] for master in masters]:
            fail_contract("master expectations differ from resolved IR")
        for memory in contract.get("memories"):
            target = lookup(targets, memory.get("target"))
            if not has_value(target):
                fail_contract(
                    f"memory target {stringify(memory.get('target'))} is absent from resolved IR"
                )
            endpoint_contract = target["endpoint"]
            for field in ["protocol", "data_width", "id_width", "clock_domain"]:
                if lookup(memory, field) != lookup(endpoint_contract, field):
                    fail_contract(
                        f"memory target {stringify(memory.get('target'))} {field} differs from resolved IR"
                    )
            address_width = endpoint_contract.get(
                "address_width", dig(ir, "fabric", "address_width")
            )
            if memory.get("address_width") != address_width:
                fail_contract(
                    f"memory target {stringify(memory.get('target'))} address_width differs from resolved IR"
                )
        image_base = dig(contract, "firmware", "image_base")
        image_regions = [
            region
            for region in ir["regions"]
            if image_base >= region["start"] and image_base < region["end"]
        ]
        if len(image_regions) != 1:
            fail_contract("firmware image base does not resolve to exactly one IR region")
        if lookup(image_regions, 0).get("target") != dig(contract, "firmware", "boot_target"):
            return fail_contract("firmware boot target differs from resolved IR")
    except KeyError as error:
        return fail_contract(f"resolved IR is missing {stringify(error.args[0])}")


def validate_output(contract, output_root, locked_outputs):
    try:
        if not (output_root or locked_outputs):
            fail_contract("output_root is required when locked_outputs are omitted")
        root = output_root and realpath(output_root)
        outputs = locked_outputs
        if outputs is None:
            lock_path = os.path.join(root, "lock.yaml")
            if not os.path.isfile(lock_path):
                fail_contract("generated output is missing lock.yaml")
            outputs = read_yaml_text(Path(lock_path).read_text())["outputs"]
        hash_(outputs, "locked outputs")
        paths = list(dig(contract, "design", "filelists").values()) + [
            dig(contract, "firmware", "build_contract")
        ]
        paths = paths + [
            f"generated/{stringify(contract.get('config'))}_design_top.sv",
            dig(contract, "design", "simulation_file"),
            "generated/simulation_contract.yaml",
            "resolved_ir.yaml",
        ]
        for path in dict.fromkeys(paths):
            relative_path(path, "referenced output path")
            if path not in outputs:
                fail_contract(f"referenced output {path} is not covered by lock.yaml")
            if root and (not os.path.isfile(os.path.join(root, path))):
                fail_contract(f"referenced output {path} does not exist")
        return list(dict.fromkeys(paths))
    except OSError as error:
        return fail_contract(f"cannot inspect generated output: {error}")


def exact_hash(value, path, required, optional=None):
    if optional is None:
        optional = []
    hash_(value, path)
    unknown = difference(difference(list(value.keys()), required), optional)
    missing = difference(required, list(value.keys()))
    if unknown:
        fail_contract(f"{path} contains unknown field {stringify(lookup(unknown, 0))}")
    if missing:
        return fail_contract(f"{path} is missing {stringify(lookup(missing, 0))}")


def hash_(value, path):
    if not (isinstance(value, dict) and all(isinstance(key, str) for key in list(value.keys()))):
        fail_contract(f"{path} must be a map")
    return value


def array(value, path):
    if not isinstance(value, list):
        fail_contract(f"{path} must be an array")
    return value


def nonempty_array(value, path):
    array(value, path)
    if not value:
        fail_contract(f"{path} must not be empty")
    return value


def integer(value, path, *, minimum, maximum=None):
    if type(value) is not int:
        fail_contract(f"{path} must be an integer")
    if value < minimum:
        fail_contract(f"{path} must be at least {stringify(minimum)}")
    if maximum and value > maximum:
        fail_contract(f"{path} must be at most {stringify(maximum)}")
    return value


def boolean(value, path):
    if not (value is True or value is False):
        fail_contract(f"{path} must be boolean")
    return value


def identifier(value, path):
    if not (isinstance(value, str) and match_pattern(value, IDENTIFIER)):
        fail_contract(f"{path} must be an identifier")
    return value


def endpoint(value, path):
    if not (
        isinstance(value, str)
        and match_pattern(
            value, re.compile("\\A[a-zA-Z_][a-zA-Z0-9_]*\\.[a-zA-Z_][a-zA-Z0-9_]*\\Z")
        )
    ):
        fail_contract(f"{path} must be instance.endpoint")
    return value


def relative_path(value, path, *, suffix=None):
    if not (isinstance(value, str) and match_pattern(value, PATH)):
        fail_contract(f"{path} must be a relative path")
    clean = stringify(os.path.normpath(Path(value)))
    if os.path.isabs(Path(value)) or clean.startswith("../"):
        fail_contract(f"{path} escapes the generated output")
    if suffix and (not clean.endswith(suffix)):
        fail_contract(f"{path} must end in {stringify(suffix)}")
    return clean


def enum(value, path, values_):
    if value not in values_:
        fail_contract(f"{path} must be one of {stringify(','.join(map(stringify, values_)))}")
    return value


def unique(values_, path):
    if len(set(values_)) != len(values_):
        return fail_contract(f"{path} contain duplicates")


def deep_copy(value):
    return copy.deepcopy(value)


def fail_contract(message):
    raise Error(message)
