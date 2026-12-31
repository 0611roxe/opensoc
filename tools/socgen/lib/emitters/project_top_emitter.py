import os

import socgen.lib.contracts.connection_graph as connection_graph
import socgen.lib.diagnostics as diagnostics
import socgen.lib.emitters.endpoint_renderer as endpoint_renderer
import socgen.lib.emitters.interrupt_router_emitter as interrupt_router_emitter
import socgen.lib.emitters.sideband_link_emitter as sideband_link_emitter
from socgen.lib.providers.masters import default_registry as master_registry
from socgen.lib.support import (
    absolute_path,
    as_dict,
    chomp,
    dig,
    flat_map_values,
    has_value,
    items,
    lookup,
    pretty_json,
    sorted_entries,
    stringify,
    subset,
    unique,
)


class Error(Exception):
    pass


def emit(ir):
    try:
        resolution = dig(ir, "source_contract", "project_resolution") or {}
        if resolution.get("provider_backend") != "instance_adapters":
            return {"files": {}, "design_names": []}
        instances = sorted_entries(resolution["instances"], key=lambda entry: entry["name"])
        registry_file = absolute_path(
            "../providers/targets/default_registry.py", os.path.dirname(__file__)
        )
        if not os.path.isfile(registry_file):
            fail_emit("project requires an external target adapter registry")
        from socgen.lib.providers.targets import default_registry as target_registry

        registry = target_registry.build()

        def render_fragment(instance):
            try:
                return registry.emit(instance["binding"], instance, context(ir, resolution))
            except diagnostics.Error as error:
                return fail_emit(stringify(error))

        fragments = [render_fragment(instance) for instance in instances]
        master_instance = resolution.get("master_instance")
        master_fragment = None
        if has_value(master_instance):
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
        top_name = f"{stringify(config)}_design_top.sv"
        if has_value(master_fragment):
            provider_module = f"socgen_{stringify(config)}_provider_top"
        else:
            provider_module = f"socgen_{stringify(config)}_design_top"
        provider_emission = emit_top(
            ir, instances, fragments, extended, resolution, module_name=provider_module
        )
        contents = provider_emission["rtl"]
        if has_value(master_fragment):
            contents = f"{stringify(contents)}\n{stringify(emit_master_top(ir, instances, fragments, master_fragment, module_name=f'socgen_{stringify(config)}_design_top', provider_module=provider_module, extended=extended))}"
        fragment_contracts = {
            "schema": 1,
            "graph": graph,
            "providers": {
                as_dict(fragment)["instance_name"]: as_dict(fragment) for fragment in fragments
            },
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
        return fail_emit(f"project composition is missing {stringify(error.args[0])}")
    except connection_graph.Error as error:
        return fail_emit(f"project connection graph is invalid: {error}")
    except endpoint_renderer.Error as error:
        return fail_emit(f"project endpoint rendering failed: {error}")


def validate_composition(ir, fragments):
    cpu_interrupt_contract(fragments)
    core = next((entry for entry in ir["masters"] if entry.get("name") == "core"), None)
    if (dig(core, "endpoint", "protocol") if core is not None else None) != "axi4":
        fail_emit("simple SoC requires an AXI4 core master")
    expected_internal = [
        entry["name"]
        for entry in flat_map_values(element.initiator_endpoints for element in fragments)
    ]
    if len(unique(expected_internal)) != len(expected_internal):
        fail_emit("provider fragments contain duplicate initiator endpoints")
    actual_internal = [
        entry.get("name")
        for entry in [entry for entry in ir["masters"] if entry.get("name") != "core"]
    ]
    if sorted_entries(actual_internal) != sorted_entries(expected_internal):
        return fail_emit("provider initiator master set does not match resolved instances")


def emit_top(ir, instances, fragments, extended, resolution, *, module_name):
    config = ir["config"]
    targets = ir["targets"]
    islands = {entry["target"]: entry for entry in ir["islands"]}
    cpu_interrupts = cpu_interrupt_contract(fragments)
    plic = instance_for_interrupt(instances, fragments, cpu_interrupts["external"])
    external_targets = get_external_targets(targets, instances, fragments)
    ports = clock_reset_ports(resolution, extended) + [
        "  AXI_BUS.Slave master_core",
        f"  output logic [{stringify(cpu_interrupts['timer']['width'] - 1)}:0] timer_irq_o",
        f"  output logic [{stringify(cpu_interrupts['software']['width'] - 1)}:0] software_irq_o",
        f"  output logic [{stringify(cpu_interrupts['external']['width'] - 1)}:0] external_irq_o",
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

    def render_irq(domain):
        return clock_signal(domain, resolution)

    def render_irq_2(domain):
        return reset_signal(domain, resolution)

    irq = interrupt_router_emitter.emit(
        instances=instances,
        fragments=fragments,
        plic=plic,
        clock_resolver=render_irq,
        reset_resolver=render_irq_2,
    )
    declarations.extend(irq["declarations"])
    connections = config_connections(resolution)
    for master in ir["masters"]:
        name = master["name"]
        domain = dig(master, "endpoint", "clock_domain")
        connections.append(f".master_{name}_clk_i({stringify(clock_signal(domain, resolution))})")
        connections.append(f".master_{name}_rst_ni({stringify(reset_signal(domain, resolution))})")
        connections.append(f".master_{name}(master_{name})")
    for target in targets:
        name = target["name"]
        domain = dig(target, "endpoint", "clock_domain")
        if any(entry["name"] == name for entry in external_targets):
            signal = f"target_{name}"
        else:
            signal = f"provider_{name}"
        connections.append(f".target_{name}_clk_i({stringify(clock_signal(domain, resolution))})")
        connections.append(f".target_{name}_rst_ni({stringify(reset_signal(domain, resolution))})")
        connections.append(f".target_{name}({signal})")
    bus_clock_assignments = get_bus_clock_assignments(ir, instances, resolution)

    def render_sideband(domain):
        return clock_signal(domain, resolution)

    def render_sideband_2(domain):
        return reset_signal(domain, resolution)

    sideband = sideband_link_emitter.emit(
        links=resolution.get("sideband_links", []),
        fragments=fragments,
        clock_resolver=render_sideband,
        reset_resolver=render_sideband_2,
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
        stringify(module_name),
        stringify(",\n".join(map(stringify, ports))),
        stringify(clock_reset_normalization(resolution)),
        stringify("\n".join(map(stringify, unique(declarations)))),
        stringify(bus_clock_assignments),
        stringify(config),
        stringify(",\n    ".join(map(stringify, connections))),
        stringify(
            "\n".join(map(stringify, flat_map_values(element.instances for element in fragments)))
        ),
        stringify("\n".join(map(stringify, sideband["instances"]))),
        stringify(irq["logic"]),
    )
    return {"rtl": rtl, "ports": ports}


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
    core = next((entry for entry in ir["masters"] if entry.get("name") == "core"), None)["endpoint"]
    core_domain = core.get("clock_domain", "fabric")

    def build_domain(domain):
        return clock_signal(domain, resolution)

    def build_domain_2(domain):
        if domain == core_domain:
            return "socgen_cpu_release_rst_ni"
        return reset_signal(domain, resolution)

    def build_role(role):
        return f"socgen_cpu_{stringify(role)}_irq"

    return {
        "endpoint": core,
        "address_width": dig(ir, "fabric", "address_width"),
        "implementation": implementation,
        "clock_signal": build_domain,
        "reset_signal": build_domain_2,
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
        f"  output logic [{stringify(cpu_interrupts['timer']['width'] - 1)}:0] timer_irq_o",
        f"  output logic [{stringify(cpu_interrupts['software']['width'] - 1)}:0] software_irq_o",
        f"  output logic [{stringify(cpu_interrupts['external']['width'] - 1)}:0] external_irq_o",
        *external_port_declarations(provider_fragments),
        *telemetry_port_declarations(ir),
    ]
    ports.extend(external_port_declarations([fragment]))
    ports.extend(fragment.ports)
    for target in external_targets:
        ports.append(f"  AXI_BUS.Master target_{target['name']}")
    core_domain = core_clock_domain(ir)
    interrupt_cdc = core_interrupt_logic(
        cpu_interrupts, instances, provider_fragments, resolution, core_domain
    )
    target_connections = [
        f".target_{target['name']}(target_{target['name']})" for target in external_targets
    ]
    provider_connections = (
        clock_reset_child_connections(resolution)
        + external_port_connections(provider_fragments)
        + [
            f".master_core({stringify(fragment.master_signal)})",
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
        stringify(module_name),
        stringify(",\n".join(map(stringify, ports))),
        stringify(clock_reset_normalization(resolution, core_domain=core_domain)),
        stringify("\n".join(map(stringify, fragment.declarations))),
        stringify(interrupt_cdc["declarations"]),
        stringify("\n".join(map(stringify, fragment.instances))),
        stringify(interrupt_cdc["logic"]),
        stringify(provider_module),
        stringify(",\n      ".join(map(stringify, provider_connections))),
    )
    return rtl


def get_bus_clock_assignments(ir, instances, resolution):
    lines = []
    for master in [master for master in ir["masters"] if master.get("name") != "core"]:
        domain = dig(master, "endpoint", "clock_domain")
        lines.extend(
            endpoint_renderer.clock_assignments(
                signal=f"master_{stringify(master.get('name'))}",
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
        if not has_value(target):
            continue
        lines.extend(
            endpoint_renderer.clock_assignments(
                signal=f"provider_{stringify(entry.get('target'))}",
                endpoint=target["endpoint"],
                clock=clock_signal(entry.get("clock_domain"), resolution),
                reset=reset_signal(entry.get("clock_domain"), resolution),
            )
        )
    return "\n".join(map(stringify, lines))


def external_port_declarations(fragments):
    ports = {}
    for port in [
        port
        for port in flat_map_values(element.external_ports for element in fragments)
        if port.get("kind") != "bus"
    ]:
        name = port["name"]
        contract = subset(port, "direction", "width", "packed")
        if name in ports and ports[name] != contract:
            fail_emit(f"external port {name} has conflicting direction or width")
        ports[name] = contract

    def make_external_port_declaration(name, contract):
        width = contract["width"]
        if width == 1 and (not has_value(contract.get("packed"))):
            range = ""
        else:
            range = f" [{stringify(width - 1)}:0]"
        if contract["direction"] == "inout":
            net = "wire"
        else:
            net = "logic"
        return f"  {stringify(contract['direction'])} {stringify(net)}{stringify(range)} {name}"

    return [make_external_port_declaration(name, contract) for (name, contract) in items(ports)]


def external_port_connections(fragments):
    return [
        f".{name}({name})"
        for name in unique(
            [
                port["name"]
                for port in [
                    port
                    for port in flat_map_values(element.external_ports for element in fragments)
                    if port.get("kind") != "bus"
                ]
            ]
        )
    ]


def context(ir, resolution):

    def make_context(name):
        return next((entry for entry in ir["targets"] if entry.get("name") == name), None)[
            "endpoint"
        ]

    def build_domain_3(domain):
        return clock_signal(domain, resolution)

    def build_domain_4(domain):
        return reset_signal(domain, resolution)

    return {
        "target_endpoint": make_context,
        "clock_signal": build_domain_3,
        "reset_signal": build_domain_4,
    }


def config_connections(resolution):
    return [
        f".fabric_clk_i({stringify(clock_signal('fabric', resolution))})",
        f".fabric_rst_ni({stringify(reset_signal('fabric', resolution))})",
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
        f"  output logic [{stringify(masters - 1)}:0][31:0] decerr_count_o",
        f"  output logic [{stringify(masters - 1)}:0][31:0] master_accepted_count_o",
        f"  output logic [{stringify(masters - 1)}:0][31:0] master_completed_count_o",
        f"  output logic [{stringify(masters - 1)}:0][31:0] master_outstanding_o",
        f"  output logic [{stringify(masters - 1)}:0][31:0] master_outstanding_hwm_o",
        f"  output logic [{stringify(masters - 1)}:0][31:0] master_command_stall_cycles_o",
        f"  output logic [{stringify(masters - 1)}:0][31:0] master_response_stall_cycles_o",
        f"  output logic [{stringify(masters - 1)}:0] master_overflow_status_o",
        f"  output logic [{stringify(masters - 1)}:0][31:0] master_command_wait_max_o",
        f"  output logic [{stringify(masters - 1)}:0][31:0] master_max_service_gap_o",
        f"  output logic [{stringify(masters - 1)}:0][31:0] master_response_error_count_o",
        f"  output logic [{stringify(masters - 1)}:0][31:0] master_cdc_high_water_o",
        f"  output logic [{stringify(targets - 1)}:0][31:0] target_cdc_high_water_o",
        f"  output logic [{stringify(targets - 1)}:0][31:0] target_queue_high_water_o",
    ]


def clock_signal(domain, resolution=None):
    if resolution is None:
        resolution = {}
    declared = lookup(resolution.get("clock_domains", {}), domain)
    if has_value(declared):
        return declared["clock_port"]
    return interrupt_router_emitter.clock_signal(domain)


def reset_signal(domain, resolution=None):
    if resolution is None:
        resolution = {}
    declared = lookup(resolution.get("clock_domains", {}), domain)
    if has_value(declared):
        return f"socgen_{domain}_rst_ni"
    return interrupt_router_emitter.reset_signal(domain)


def clock_reset_normalization(resolution, *, core_domain=None):
    domains = resolution.get("clock_domains", {})
    if not domains:
        return ""
    lines = []
    for domain, contract in items(ordered_clock_domains(domains)):
        if contract.get("reset_active", "low") == "low":
            raw_reset = contract["reset_port"]
        else:
            raw_reset = f"~{stringify(contract['reset_port'])}"
        lines.append(f"  logic socgen_{domain}_rst_ni;")
        lines.append(
            chomp(
                f"""ocn_reset_sync i_socgen_{domain}_reset_sync (
  .clk_i({stringify(contract["clock_port"])}), .arst_ni({stringify(raw_reset)}),
  .rst_ni(socgen_{domain}_rst_ni)
);
"""
            )
        )
    if has_value(core_domain):
        lines.extend(cpu_release_logic(domains, core_domain))
    return "\n".join(map(stringify, lines))


def cpu_release_logic(domains, core_domain):
    fabric = domains.get("fabric") or fail_emit(
        "static reset policy requires a fabric clock domain"
    )
    core = lookup(domains, core_domain) or fail_emit(
        f"CPU references unknown reset domain {stringify(core_domain)}"
    )
    lines = []
    ready = ["socgen_fabric_rst_ni"]
    for domain, _contract in items(ordered_clock_domains(domains)):
        if domain == "fabric":
            continue
        signal = f"socgen_{domain}_ready_fabric_ni"
        ready.append(signal)
        lines.append(f"  logic {signal};")
        lines.append(
            chomp(
                f"""ocn_reset_sync i_socgen_{domain}_ready_fabric_sync (
  .clk_i({stringify(fabric["clock_port"])}), .arst_ni(socgen_{domain}_rst_ni),
  .rst_ni({signal})
);
"""
            )
        )
    lines.append("  logic socgen_reset_prereq_ni;")
    lines.append("  logic [3:0] socgen_cpu_release_q;")
    lines.append("  logic socgen_cpu_release_rst_ni;")
    lines.append(
        f"  assign socgen_reset_prereq_ni = {stringify(' & '.join(map(stringify, ready)))};"
    )
    lines.append(
        chomp(
            f"""always_ff @(posedge {stringify(fabric["clock_port"])} or negedge socgen_reset_prereq_ni) begin
  if (!socgen_reset_prereq_ni)
    socgen_cpu_release_q <= '0;
  else
    socgen_cpu_release_q <= {{socgen_cpu_release_q[2:0], 1'b1}};
end
"""
        )
    )
    if core_domain == "fabric":
        lines.append("  assign socgen_cpu_release_rst_ni = socgen_cpu_release_q[3];")
    else:
        lines.append('  (* ASYNC_REG = "TRUE" *) logic [1:0] socgen_cpu_release_sync_q;')
        lines.append(
            chomp(
                f"""always_ff @(posedge {stringify(core["clock_port"])} or negedge socgen_{stringify(core_domain)}_rst_ni) begin
  if (!socgen_{stringify(core_domain)}_rst_ni)
    socgen_cpu_release_sync_q <= '0;
  else
    socgen_cpu_release_sync_q <= {{socgen_cpu_release_sync_q[0], socgen_cpu_release_q[3]}};
end
assign socgen_cpu_release_rst_ni = socgen_cpu_release_sync_q[1];
"""
            )
        )
    return lines


def core_interrupt_logic(interrupts, instances, fragments, resolution, core_domain):
    declarations = []
    logic = []
    for role, interrupt in items(interrupts):
        width = interrupt["width"]
        output = f"{stringify(role)}_irq_o"
        cpu_signal = f"socgen_cpu_{stringify(role)}_irq"
        if role == "external":
            source_domain = "fabric"
        else:
            source_domain = instance_for_interrupt(instances, fragments, interrupt)["clock_domain"]
        if source_domain == core_domain:
            declarations.append(f"  logic [{stringify(width - 1)}:0] {stringify(cpu_signal)};")
            logic.append(f"  assign {stringify(cpu_signal)} = {stringify(output)};")
            continue
        source_signal = f"socgen_{stringify(role)}_irq_source_q"
        meta_signal = f"{stringify(cpu_signal)}_meta"
        declarations.append(f"  logic [{stringify(width - 1)}:0] {stringify(source_signal)};")
        declarations.append(
            f'  (* ASYNC_REG = "TRUE" *) logic [{stringify(width - 1)}:0] {stringify(meta_signal)}, {stringify(cpu_signal)};'
        )
        source_clock = clock_signal(source_domain, resolution)
        source_reset = reset_signal(source_domain, resolution)
        clock = clock_signal(core_domain, resolution)
        reset = reset_signal(core_domain, resolution)
        logic.append(
            chomp(
                f"""always_ff @(posedge {stringify(source_clock)} or negedge {stringify(source_reset)}) begin
  if (!{stringify(source_reset)})
    {stringify(source_signal)} <= '0;
  else
    {stringify(source_signal)} <= {stringify(output)};
end
always_ff @(posedge {clock} or negedge {stringify(reset)}) begin
  if (!{stringify(reset)}) begin
    {stringify(meta_signal)} <= '0;
    {stringify(cpu_signal)} <= '0;
  end else begin
    {stringify(meta_signal)} <= {stringify(source_signal)};
    {stringify(cpu_signal)} <= {stringify(meta_signal)};
  end
end
"""
            )
        )
    return {
        "declarations": "\n".join(map(stringify, declarations)),
        "logic": "\n".join(map(stringify, logic)),
    }


def core_clock_domain(ir):
    return next((entry for entry in ir["masters"] if entry.get("name") == "core"), None)[
        "endpoint"
    ].get("clock_domain", "fabric")


def clock_reset_ports(resolution, mixed):
    declared = resolution.get("clock_domains", {})
    if declared:
        return unique(
            flat_map_values(
                [
                    f"  input logic {stringify(domain['clock_port'])}",
                    f"  input logic {stringify(domain['reset_port'])}",
                ]
                for (_name, domain) in items(ordered_clock_domains(declared))
            )
        )
    if has_value(mixed):
        domains = ["fabric", "apb", "ahb"]
    else:
        domains = ["fabric", "apb"]
    return flat_map_values(
        [
            f"  input logic {stringify(clock_signal(domain))}",
            f"  input logic {stringify(reset_signal(domain))}",
        ]
        for domain in domains
    )


def clock_reset_child_connections(resolution):
    declared = resolution.get("clock_domains", {})
    if not declared:
        return [
            ".fabric_clk_i(fabric_clk_i)",
            ".fabric_rst_ni(fabric_rst_ni)",
            ".apb_clk_i(apb_clk_i)",
            ".apb_rst_ni(apb_rst_ni)",
        ]

    def build_name(_name, domain):
        clock_port = domain["clock_port"]
        reset_port = domain["reset_port"]
        return [
            f".{stringify(clock_port)}({stringify(clock_port)})",
            f".{stringify(reset_port)}({stringify(reset_port)})",
        ]

    return flat_map_values(
        build_name(_name, domain) for (_name, domain) in items(ordered_clock_domains(declared))
    )


def ordered_clock_domains(domains):

    def make_ordered_clock_domain(name, _domain):
        return [0 if name == "fabric" else 1, name]

    return sorted_entries(items(domains), key=lambda pair: make_ordered_clock_domain(*pair))


def get_external_targets(targets, instances, fragments):
    bound_targets = [entry["target"] for entry in instances]
    explicit_bus_targets = [
        entry
        for entry in (
            port["name"].removeprefix("target_") if port.get("kind") == "bus" else None
            for port in flat_map_values(element.external_ports for element in fragments)
        )
        if entry is not None and entry is not False
    ]

    def build_target_2(target):
        name = target["name"]
        return name not in bound_targets or name in explicit_bus_targets

    return [target for target in targets if build_target_2(target)]


def cpu_interrupt_contract(fragments):
    outputs = flat_map_values(element.interrupt_outputs for element in fragments)

    def build_role_2(role):
        matches = [entry for entry in outputs if entry.get("cpu_role") == role]
        if len(matches) != 1:
            fail_emit(f"simple SoC requires exactly one {stringify(role)} CPU interrupt provider")
        output = matches[0]
        if not (type(output.get("width")) is int and output.get("width") > 0):
            fail_emit(f"{stringify(role)} CPU interrupt width must be positive")
        return [role, output]

    roles = dict(build_role_2(role) for role in ["timer", "software", "external"])
    if roles["timer"]["width"] != roles["software"]["width"]:
        fail_emit("timer and software interrupt widths must match")
    return roles


def instance_for_interrupt(instances, fragments, interrupt):
    fragment_index = next(
        (
            pos
            for (pos, fragment) in enumerate(fragments)
            if interrupt in fragment.interrupt_outputs
        ),
        None,
    )
    if not has_value(fragment_index):
        fail_emit(f"cannot resolve interrupt provider {interrupt['name']}")
    return instances[fragment_index]


def fail_emit(message):
    raise Error(message)
