"""Compose project providers, bus ports, CPU and signal bindings into SystemVerilog."""

from functools import partial
from pathlib import Path

import socgen.lib.contracts.connection_graph as connection_graph
import socgen.lib.diagnostics as diagnostics
import socgen.lib.emitters.endpoint_renderer as endpoint_renderer
import socgen.lib.emitters.interrupt_router_emitter as interrupt_router_emitter
import socgen.lib.emitters.sideband_link_emitter as sideband_link_emitter
from socgen.lib.emitters.project_clocks import Error as Error
from socgen.lib.emitters.project_clocks import (
    clock_reset_child_connections,
    clock_reset_normalization,
    clock_reset_ports,
    clock_signal,
    core_interrupt_logic,
    fail_emit,
    instance_for_interrupt,
    reset_signal,
)
from socgen.lib.providers.masters import default_registry as master_registry
from socgen.lib.support import (
    as_dict,
    dig,
    flat_map_values,
    pretty_json,
    stringify,
    subset,
    unique,
)


def emit(ir: dict) -> dict:
    try:
        resolution = dig(ir, "source_contract", "project_resolution") or {}
        if resolution.get("provider_backend") != "instance_adapters":
            return {"files": {}, "design_names": []}
        instances = sorted(resolution["instances"], key=lambda entry: entry["name"])
        registry_file = (
            Path(__file__).resolve().parents[1] / "providers/targets/default_registry.py"
        )
        if not registry_file.is_file():
            fail_emit("project requires an external target adapter registry")
        from socgen.lib.providers.targets import default_registry as target_registry

        registry = target_registry.build()
        bindings = context(ir, resolution)
        try:
            fragments = [
                registry.emit(instance["binding"], instance, bindings.copy())
                for instance in instances
            ]
        except diagnostics.Error as error:
            fail_emit(str(error))
        master_instance = resolution.get("master_instance")
        master_fragment = None
        if master_instance is not None:
            implementation = selected_core_implementation(ir)
            master_fragment = master_registry.build().emit(
                master_instance["binding"],
                master_instance,
                master_context(ir, implementation, resolution),
            )
        graph = connection_graph.build(
            ir=ir,
            instances=instances,
            fragments=fragments,
            master_fragment=master_fragment,
            sideband_links=resolution.get("sideband_links", []),
        )
        validate_composition(ir, fragments)
        extended = any(
            bool(fragment.initiator_endpoints) or bool(fragment.sideband_endpoints)
            for fragment in fragments
        )
        config = ir["config"]
        top_name = f"{config}_design_top.sv"
        design_module = f"socgen_{config}_design_top"
        provider_module = (
            f"socgen_{config}_provider_top" if master_fragment is not None else design_module
        )
        contents = emit_top(
            ir, instances, fragments, extended, resolution, module_name=provider_module
        )
        if master_fragment is not None:
            wrapper = emit_master_top(
                ir,
                instances,
                fragments,
                master_fragment,
                module_name=design_module,
                provider_module=provider_module,
                extended=extended,
            )
            contents += f"\n{wrapper}"
        providers = [as_dict(fragment) for fragment in fragments]
        fragment_contracts = {
            "schema": 1,
            "graph": graph,
            "providers": {record["instance_name"]: record for record in providers},
            "master": as_dict(master_fragment) if master_fragment is not None else None,
        }
        contract_name = f"{ir['config']}_provider_fragments.json"
        connection_name = f"{ir['config']}_connection_report.json"
        return {
            "files": {
                top_name: contents,
                contract_name: pretty_json(fragment_contracts) + "\n",
                connection_name: pretty_json(graph) + "\n",
            },
            "design_names": [top_name],
            "top_name": top_name,
            "artifact_names": [contract_name, connection_name],
            "fragment_contracts": fragment_contracts,
        }
    except KeyError as error:
        return fail_emit(f"project composition is missing {error.args[0]}")
    except connection_graph.Error as error:
        return fail_emit(f"project connection graph is invalid: {error}")
    except endpoint_renderer.Error as error:
        return fail_emit(f"project endpoint rendering failed: {error}")


def core_endpoint(ir: dict) -> dict:
    for master in ir["masters"]:
        if master["name"] == "core":
            return master["endpoint"]
    fail_emit("simple SoC requires an AXI4 core master")


def validate_composition(ir: dict, fragments: list) -> None:
    if core_endpoint(ir)["protocol"] != "axi4":
        fail_emit("simple SoC requires an AXI4 core master")
    expected_internal = [
        entry["name"]
        for entry in flat_map_values(element.initiator_endpoints for element in fragments)
    ]
    if len(set(expected_internal)) != len(expected_internal):
        fail_emit("provider fragments contain duplicate initiator endpoints")
    actual_internal = [entry.get("name") for entry in ir["masters"] if entry["name"] != "core"]
    if sorted(actual_internal) != sorted(expected_internal):
        return fail_emit("provider initiator master set does not match resolved instances")


def emit_top(
    ir: dict,
    instances: list[dict],
    fragments: list,
    extended: bool,
    resolution: dict,
    *,
    module_name: str,
) -> str:
    config = ir["config"]
    targets = ir["targets"]
    islands = {entry["target"]: entry for entry in ir["islands"]}
    cpu_interrupts = cpu_interrupt_contract(fragments)
    plic = instance_for_interrupt(instances, fragments, cpu_interrupts["external"])
    external_targets = get_external_targets(targets, instances, fragments)
    ports = clock_reset_ports(resolution, extended) + [
        "  AXI_BUS.Slave master_core",
        f"  output logic [{cpu_interrupts['timer']['width'] - 1}:0] timer_irq_o",
        f"  output logic [{cpu_interrupts['software']['width'] - 1}:0] software_irq_o",
        f"  output logic [{cpu_interrupts['external']['width'] - 1}:0] external_irq_o",
        *external_port_declarations(fragments),
        *telemetry_port_declarations(ir),
    ]
    for target in external_targets:
        ports.append(f"  AXI_BUS.Master target_{target['name']}")
    address_width = dig(ir, "fabric", "address_width")
    declarations = target_declarations(targets, islands, external_targets, address_width)
    for master in [master for master in ir["masters"] if master.get("name") != "core"]:
        declarations.append(
            endpoint_renderer.declaration(
                signal=f"master_{master['name']}",
                endpoint=master["endpoint"],
                address_width=address_width,
            )
        )
    declarations.extend(flat_map_values(element.declarations for element in fragments))

    irq = interrupt_router_emitter.emit(
        instances=instances,
        fragments=fragments,
        plic=plic,
        clock_resolver=partial(clock_signal, resolution=resolution),
        reset_resolver=partial(reset_signal, resolution=resolution),
    )
    declarations.extend(irq["declarations"])
    connections = config_connections(resolution)
    for master in ir["masters"]:
        name = master["name"]
        domain = dig(master, "endpoint", "clock_domain")
        connections.append(f".master_{name}_clk_i({clock_signal(domain, resolution)})")
        connections.append(f".master_{name}_rst_ni({reset_signal(domain, resolution)})")
        connections.append(f".master_{name}(master_{name})")
    for target in targets:
        name = target["name"]
        domain = dig(target, "endpoint", "clock_domain")
        if any(entry["name"] == name for entry in external_targets):
            signal = f"target_{name}"
        else:
            signal = f"provider_{name}"
        connections.append(f".target_{name}_clk_i({clock_signal(domain, resolution)})")
        connections.append(f".target_{name}_rst_ni({reset_signal(domain, resolution)})")
        connections.append(f".target_{name}({signal})")
    bus_clock_assignments = get_bus_clock_assignments(ir, instances, resolution)

    sideband = sideband_link_emitter.emit(
        links=resolution.get("sideband_links", []),
        fragments=fragments,
        clock_resolver=partial(clock_signal, resolution=resolution),
        reset_resolver=partial(reset_signal, resolution=resolution),
    )
    declarations.extend(sideband["declarations"])
    rtl = """// Generated instance-adapter project composition. Do not edit.
module {} (
{}
);
{}
{}
{}
socgen_{}_typed_fabric_top i_fabric (
    {}
  );
{}
{}
{}
endmodule
""".format(
        module_name,
        ",\n".join(ports),
        clock_reset_normalization(resolution),
        "\n".join(unique(declarations)),
        bus_clock_assignments,
        config,
        ",\n    ".join(connections),
        "\n".join(line for fragment in fragments for line in fragment.instances),
        "\n".join(sideband["instances"]),
        irq["logic"],
    )
    return rtl


def target_declarations(targets, islands, external_targets, address_width):

    def build_target(target):
        name = target["name"]
        if any(entry["name"] == name for entry in external_targets):
            return None
        endpoint = target["endpoint"]
        count = None
        if name in islands:
            count = len(islands[name]["peripherals"])
        return endpoint_renderer.declaration(
            signal=f"provider_{name}",
            endpoint=endpoint,
            address_width=address_width,
            array_size=count,
        )

    return [
        entry
        for entry in (build_target(target) for target in targets)
        if entry is not None and entry is not False
    ]


def selected_core_implementation(ir):
    implementations = dig(ir, "source_contract", "master_implementations") or []
    return next((entry for entry in implementations if entry.get("master") == "core"), None)


def master_context(ir, implementation, resolution):
    core = core_endpoint(ir)
    core_domain = core.get("clock_domain", "fabric")

    def core_reset(domain):
        if domain == core_domain:
            return "socgen_cpu_release_rst_ni"
        return reset_signal(domain, resolution)

    def build_role(role):
        return f"socgen_cpu_{role}_irq"

    return {
        "endpoint": core,
        "address_width": dig(ir, "fabric", "address_width"),
        "implementation": implementation,
        "clock_signal": partial(clock_signal, resolution=resolution),
        "reset_signal": core_reset,
        "interrupt_signal": build_role,
    }


def emit_master_top(
    ir, instances, provider_fragments, fragment, *, module_name, provider_module, extended
):
    resolution = dig(ir, "source_contract", "project_resolution") or {}
    cpu_interrupts = cpu_interrupt_contract(provider_fragments)
    targets = ir["targets"]
    external_targets = get_external_targets(targets, instances, provider_fragments)
    ports = clock_reset_ports(resolution, extended) + [
        f"  output logic [{cpu_interrupts['timer']['width'] - 1}:0] timer_irq_o",
        f"  output logic [{cpu_interrupts['software']['width'] - 1}:0] software_irq_o",
        f"  output logic [{cpu_interrupts['external']['width'] - 1}:0] external_irq_o",
        *external_port_declarations(provider_fragments),
        *telemetry_port_declarations(ir),
    ]
    ports.extend(external_port_declarations([fragment]))
    ports.extend(fragment.ports)
    for target in external_targets:
        ports.append(f"  AXI_BUS.Master target_{target['name']}")
    core_domain = core_endpoint(ir).get("clock_domain", "fabric")
    interrupt_cdc = core_interrupt_logic(
        cpu_interrupts, instances, provider_fragments, resolution, core_domain
    )
    target_connections = [
        f".target_{target['name']}(target_{target['name']})" for target in external_targets
    ]
    provider_connections = (
        clock_reset_child_connections(resolution, extended)
        + external_port_connections(provider_fragments)
        + [
            f".master_core({fragment.master_signal})",
            ".timer_irq_o(timer_irq_o)",
            ".software_irq_o(software_irq_o)",
            ".external_irq_o(external_irq_o)",
            ".fabric_idle_o(fabric_idle_o)",
            ".decerr_count_o(decerr_count_o)",
            ".master_accepted_count_o(master_accepted_count_o)",
            ".master_completed_count_o(master_completed_count_o)",
            ".master_outstanding_o(master_outstanding_o)",
            ".master_outstanding_hwm_o(master_outstanding_hwm_o)",
            ".master_command_stall_cycles_o(master_command_stall_cycles_o)",
            ".master_response_stall_cycles_o(master_response_stall_cycles_o)",
            ".master_overflow_status_o(master_overflow_status_o)",
            ".master_command_wait_max_o(master_command_wait_max_o)",
            ".master_max_service_gap_o(master_max_service_gap_o)",
            ".master_response_error_count_o(master_response_error_count_o)",
            ".master_cdc_high_water_o(master_cdc_high_water_o)",
            ".target_cdc_high_water_o(target_cdc_high_water_o)",
            ".target_queue_high_water_o(target_queue_high_water_o)",
            *target_connections,
        ]
    )
    rtl = """// Generated composition for the selected master provider adapter.
module {} (
{}
);
{}
{}
{}
{}

{}

  {} i_provider (
    {}
  );
endmodule
""".format(
        module_name,
        ",\n".join(ports),
        clock_reset_normalization(resolution, core_domain=core_domain),
        "\n".join(fragment.declarations),
        interrupt_cdc["declarations"],
        "\n".join(fragment.instances),
        interrupt_cdc["logic"],
        provider_module,
        ",\n      ".join(provider_connections),
    )
    return rtl


def get_bus_clock_assignments(ir, instances, resolution):
    lines = []
    for master in [master for master in ir["masters"] if master.get("name") != "core"]:
        domain = dig(master, "endpoint", "clock_domain")
        lines.extend(
            endpoint_renderer.clock_assignments(
                signal=f"master_{master['name']}",
                endpoint=master["endpoint"],
                clock=clock_signal(domain, resolution),
                reset=reset_signal(domain, resolution),
            )
        )
    for entry in instances:
        target = next(
            (
                candidate
                for candidate in ir["targets"]
                if candidate.get("name") == entry.get("target")
            ),
            None,
        )
        if target is None:
            continue
        lines.extend(
            endpoint_renderer.clock_assignments(
                signal=f"provider_{entry['target']}",
                endpoint=target["endpoint"],
                clock=clock_signal(entry.get("clock_domain"), resolution),
                reset=reset_signal(entry.get("clock_domain"), resolution),
            )
        )
    return "\n".join(map(stringify, lines))


def external_ports(fragments: list) -> dict[str, dict]:
    ports = {}
    for fragment in fragments:
        for port in fragment.external_ports:
            if port.get("kind") == "bus":
                continue
            name = port["name"]
            contract = subset(port, "direction", "width", "packed")
            if name in ports and ports[name] != contract:
                fail_emit(f"external port {name} has conflicting direction or width")
            ports[name] = contract
    return ports


def external_port_declarations(fragments: list) -> list[str]:
    result = []
    for name, contract in external_ports(fragments).items():
        width = contract["width"]
        shape = "" if width == 1 and not contract.get("packed") else f" [{width - 1}:0]"
        net = "wire" if contract["direction"] == "inout" else "logic"
        result.append(f"  {contract['direction']} {net}{shape} {name}")
    return result


def external_port_connections(fragments: list) -> list[str]:
    return [f".{name}({name})" for name in external_ports(fragments)]


def context(ir: dict, resolution: dict) -> dict:
    endpoints = {entry["name"]: entry["endpoint"] for entry in ir["targets"]}

    def endpoint(name: str) -> dict:
        if name not in endpoints:
            fail_emit(f"provider references unknown target {name}")
        return endpoints[name]

    return {
        "target_endpoint": endpoint,
        "clock_signal": partial(clock_signal, resolution=resolution),
        "reset_signal": partial(reset_signal, resolution=resolution),
    }


def config_connections(resolution):
    return [
        f".fabric_clk_i({clock_signal('fabric', resolution)})",
        f".fabric_rst_ni({reset_signal('fabric', resolution)})",
        ".cfg_awaddr_i('0)",
        ".cfg_awvalid_i(1'b0)",
        ".cfg_awready_o()",
        ".cfg_wdata_i('0)",
        ".cfg_wstrb_i('0)",
        ".cfg_wvalid_i(1'b0)",
        ".cfg_wready_o()",
        ".cfg_bresp_o()",
        ".cfg_bvalid_o()",
        ".cfg_bready_i(1'b0)",
        ".cfg_araddr_i('0)",
        ".cfg_arvalid_i(1'b0)",
        ".cfg_arready_o()",
        ".cfg_rdata_o()",
        ".cfg_rresp_o()",
        ".cfg_rvalid_o()",
        ".cfg_rready_i(1'b0)",
        ".fabric_enable_o()",
        ".quiesce_o()",
        ".cfg_apply_pulse_o()",
        ".fabric_idle_o(fabric_idle_o)",
        ".master_cfg_o()",
        ".decerr_count_o(decerr_count_o)",
        ".master_accepted_count_o(master_accepted_count_o)",
        ".master_completed_count_o(master_completed_count_o)",
        ".master_outstanding_o(master_outstanding_o)",
        ".master_outstanding_hwm_o(master_outstanding_hwm_o)",
        ".master_command_stall_cycles_o(master_command_stall_cycles_o)",
        ".master_response_stall_cycles_o(master_response_stall_cycles_o)",
        ".master_overflow_status_o(master_overflow_status_o)",
        ".master_command_wait_max_o(master_command_wait_max_o)",
        ".master_max_service_gap_o(master_max_service_gap_o)",
        ".master_response_error_count_o(master_response_error_count_o)",
        ".master_cdc_high_water_o(master_cdc_high_water_o)",
        ".target_cdc_high_water_o(target_cdc_high_water_o)",
        ".target_queue_high_water_o(target_queue_high_water_o)",
    ]


def telemetry_port_declarations(ir):
    masters = len(ir["masters"])
    targets = len(ir["targets"])
    return [
        "  output logic fabric_idle_o",
        f"  output logic [{masters - 1}:0][31:0] decerr_count_o",
        f"  output logic [{masters - 1}:0][31:0] master_accepted_count_o",
        f"  output logic [{masters - 1}:0][31:0] master_completed_count_o",
        f"  output logic [{masters - 1}:0][31:0] master_outstanding_o",
        f"  output logic [{masters - 1}:0][31:0] master_outstanding_hwm_o",
        f"  output logic [{masters - 1}:0][31:0] master_command_stall_cycles_o",
        f"  output logic [{masters - 1}:0][31:0] master_response_stall_cycles_o",
        f"  output logic [{masters - 1}:0] master_overflow_status_o",
        f"  output logic [{masters - 1}:0][31:0] master_command_wait_max_o",
        f"  output logic [{masters - 1}:0][31:0] master_max_service_gap_o",
        f"  output logic [{masters - 1}:0][31:0] master_response_error_count_o",
        f"  output logic [{masters - 1}:0][31:0] master_cdc_high_water_o",
        f"  output logic [{targets - 1}:0][31:0] target_cdc_high_water_o",
        f"  output logic [{targets - 1}:0][31:0] target_queue_high_water_o",
    ]


def get_external_targets(targets: list[dict], instances: list[dict], fragments: list) -> list[dict]:
    bound = {entry["target"] for entry in instances}
    buses = {
        port["name"].removeprefix("target_")
        for fragment in fragments
        for port in fragment.external_ports
        if port.get("kind") == "bus"
    }
    return [target for target in targets if target["name"] not in bound or target["name"] in buses]


def cpu_interrupt_contract(fragments):
    outputs = flat_map_values(element.interrupt_outputs for element in fragments)

    def interrupt_role(role):
        matches = [entry for entry in outputs if entry.get("cpu_role") == role]
        if len(matches) != 1:
            fail_emit(f"simple SoC requires exactly one {role} CPU interrupt provider")
        output = matches[0]
        if not (type(output.get("width")) is int and output.get("width") > 0):
            fail_emit(f"{role} CPU interrupt width must be positive")
        return [role, output]

    roles = dict(interrupt_role(role) for role in ["timer", "software", "external"])
    if roles["timer"]["width"] != roles["software"]["width"]:
        fail_emit("timer and software interrupt widths must match")
    return roles
