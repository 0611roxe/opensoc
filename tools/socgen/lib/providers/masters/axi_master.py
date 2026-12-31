import re

import socgen.lib.contracts.sv_constant as sv_constant
import socgen.lib.diagnostics as diagnostics
from socgen.lib.providers.masters.fragment import Fragment
from socgen.lib.support import (
    chomp,
    difference,
    dig,
    has_value,
    intersection,
    items,
    match_pattern,
    stringify,
)


class AxiMaster:
    AXI_FIELDS = [
        "awid",
        "awaddr",
        "awlen",
        "awsize",
        "awburst",
        "awlock",
        "awcache",
        "awprot",
        "awvalid",
        "awready",
        "wdata",
        "wstrb",
        "wlast",
        "wvalid",
        "wready",
        "bid",
        "bresp",
        "bvalid",
        "bready",
        "arid",
        "araddr",
        "arlen",
        "arsize",
        "arburst",
        "arlock",
        "arcache",
        "arprot",
        "arvalid",
        "arready",
        "rid",
        "rdata",
        "rresp",
        "rlast",
        "rvalid",
        "rready",
    ]
    ADAPTER_OUTPUTS = [
        "awready",
        "wready",
        "bid",
        "bresp",
        "bvalid",
        "arready",
        "rid",
        "rdata",
        "rresp",
        "rlast",
        "rvalid",
    ]
    WIDTH_KIND = {
        "awid": "id",
        "arid": "id",
        "bid": "id",
        "rid": "id",
        "awaddr": "address",
        "araddr": "address",
        "wdata": "data",
        "rdata": "data",
        "wstrb": "strobe",
        "awlen": "len",
        "arlen": "len",
        "awsize": "size",
        "arsize": "size",
        "awburst": "burst",
        "arburst": "burst",
        "awlock": "bit",
        "arlock": "bit",
        "awcache": "cache",
        "arcache": "cache",
        "awprot": "prot",
        "arprot": "prot",
        "bresp": "resp",
        "rresp": "resp",
        "awvalid": "bit",
        "awready": "bit",
        "wlast": "bit",
        "wvalid": "bit",
        "wready": "bit",
        "bvalid": "bit",
        "bready": "bit",
        "arvalid": "bit",
        "arready": "bit",
        "rlast": "bit",
        "rvalid": "bit",
        "rready": "bit",
    }
    REQUIRED_PORT_ROLES = ["clock", "reset"]
    OPTIONAL_PORT_ROLES = [
        "boot_addr",
        "hart_id",
        "external_irq",
        "software_irq",
        "timer_irq",
        "debug_req",
    ]

    def validate(self, instance, context):
        endpoint = context["endpoint"]
        implementation = context["implementation"]
        integration = implementation and implementation.get("integration")
        valid = (
            endpoint.get("protocol") == "axi4"
            and endpoint.get("data_width") in [32, 64]
            and (context["address_width"] == 32)
            and (endpoint.get("id_width") > 0)
            and implementation
            and (implementation.get("protocol") == endpoint.get("protocol"))
            and (implementation.get("data_width") == endpoint.get("data_width"))
            and (implementation.get("address_width") == context["address_width"])
            and (implementation.get("id_width") == endpoint.get("id_width"))
            and isinstance(integration, dict)
            and (integration.get("kind") == "flat_axi_master")
            and isinstance(integration.get("adapter_module"), str)
        )
        if not has_value(valid):
            self.fail_adapter(
                "manifest AXI master endpoint/provider contract mismatch or missing AXI4 integration contract"
            )
        if implementation.get("reset_polarity") not in ["active_low", "active_high"]:
            self.fail_adapter(
                "manifest AXI master reset polarity must be active_low or active_high"
            )
        self.validate_integration(integration, endpoint)
        if dig(instance, "parameters", "hart_count") != 1:
            return self.fail_adapter("manifest AXI master requires one hart")

    def emit(self, instance, context):
        endpoint = context["endpoint"]
        implementation = context["implementation"]
        integration = implementation["integration"]
        ports = integration["ports"]
        axi_ports = integration["axi_ports"]
        core_domain = endpoint.get("clock_domain", "fabric")
        core_clk = context["clock_signal"](core_domain)
        core_reset = context["reset_signal"](core_domain)
        if implementation["reset_polarity"] == "active_high":
            core_reset = f"~{stringify(core_reset)}"

        def render_interrupt_signal(role):
            return f"socgen_cpu_{stringify(role)}_irq"

        interrupt_signal = context.get("interrupt_signal", render_interrupt_signal)
        return Fragment(
            top_suffix="axi_cpu_top",
            master_signal="master_core",
            bus_endpoints=[
                {
                    "name": f"{instance['name']}.bus",
                    "direction": "initiator",
                    "protocol": endpoint["protocol"],
                    "signal": "master_core",
                    "address_width": context["address_width"],
                    "data_width": endpoint["data_width"],
                    "id_width": endpoint["id_width"],
                    "user_width": endpoint.get("user_width", 1),
                    "clock_domain": core_domain,
                    "required": True,
                }
            ],
            external_ports=self.boot_port(integration),
            declarations=[self.axi_declarations(endpoint)],
            instances=[
                self.adapter_instance(endpoint, integration["adapter_module"]),
                self.wrapper_instance(
                    endpoint,
                    implementation["wrapper_module"],
                    integration,
                    ports,
                    axi_ports,
                    core_clk,
                    core_reset,
                    interrupt_signal,
                ),
            ],
            design_sources=[],
            simulation_sources=[],
        )

    def validate_integration(self, integration, endpoint):
        if integration.get("kind") != "flat_axi_master":
            self.fail_adapter("manifest AXI master integration has unknown kind")
        self.identifier(integration.get("adapter_module"), "adapter_module")
        ports = integration.get("ports")
        if not isinstance(ports, dict):
            self.fail_adapter("manifest AXI master integration ports must be a map")
        missing = difference(AxiMaster.REQUIRED_PORT_ROLES, list(ports.keys()))
        if missing:
            self.fail_adapter(
                f"manifest AXI master integration is missing ports: {stringify(', '.join(map(stringify, missing)))}"
            )
        unknown = difference(
            list(ports.keys()), AxiMaster.REQUIRED_PORT_ROLES + AxiMaster.OPTIONAL_PORT_ROLES
        )
        if unknown:
            self.fail_adapter(
                f"manifest AXI master integration has unknown ports: {stringify(', '.join(map(stringify, unknown)))}"
            )
        for role, name in items(ports):
            self.identifier(name, f"ports.{stringify(role)}")
        axi_ports = integration.get("axi_ports")
        if not isinstance(axi_ports, dict):
            self.fail_adapter("manifest AXI master integration axi_ports must be a map")
        missing = difference(AxiMaster.AXI_FIELDS, list(axi_ports.keys()))
        if missing:
            self.fail_adapter(
                f"manifest AXI master integration is missing AXI ports: {stringify(', '.join(map(stringify, missing)))}"
            )
        for field in AxiMaster.AXI_FIELDS:
            self.identifier(axi_ports[field], f"axi_ports.{field}")
        constants = integration.get("constants", {})
        if not isinstance(constants, dict):
            self.fail_adapter("manifest AXI master integration constants must be a map")
        for port, value in items(constants):
            self.identifier(port, f"constants.{port}")
            self.validate_constant(value, f"constants.{port}")
        bound_ports = list(ports.values()) + list(axi_ports.values())
        collisions = intersection(list(constants.keys()), bound_ports)
        if collisions:
            self.fail_adapter(
                f"manifest AXI master integration constants collide with bound ports: {stringify(', '.join(map(stringify, collisions)))}"
            )
        widths = integration.get("widths", {})
        if not isinstance(widths, dict):
            self.fail_adapter("manifest AXI master integration widths must be a map")
        for role in ["boot_addr", "hart_id", "external_irq"]:
            if role not in ports:
                continue
            value = widths.get(role, 1)
            if not (type(value) is int and value > 0):
                self.fail_adapter(f"integration width {stringify(role)} must be a positive integer")
        prefix = integration.get("external_irq_prefix_zeros", 0)
        if not (type(prefix) is int and prefix >= 0):
            self.fail_adapter("external_irq_prefix_zeros must be a non-negative integer")
        if "external_irq" in ports and prefix >= widths.get("external_irq", 1):
            self.fail_adapter("external IRQ width must include the requested prefix")
        return endpoint

    def validate_constant(self, value, label):
        try:
            return sv_constant.normalize(value)
        except ValueError as error:
            return self.fail_adapter(f"integration {label} {error}")

    def constant_literal(self, value):
        return sv_constant.normalize(value)

    def boot_port(self, integration):
        if "boot_addr" not in integration["ports"]:
            return []
        return [
            {
                "name": "boot_addr_i",
                "direction": "input",
                "width": 32,
                "required": True,
                "default_policy": "reset_vector",
            }
        ]

    def axi_declarations(self, endpoint):
        data_width = endpoint["data_width"]
        address_width = endpoint.get("address_width", 32)
        id_width = endpoint["id_width"]

        def build_field(field):
            if AxiMaster.WIDTH_KIND[field] == "id":
                width = id_width
            elif AxiMaster.WIDTH_KIND[field] == "address":
                width = address_width
            elif AxiMaster.WIDTH_KIND[field] == "data":
                width = data_width
            elif AxiMaster.WIDTH_KIND[field] == "strobe":
                width = data_width // 8
            elif AxiMaster.WIDTH_KIND[field] == "len":
                width = 8
            elif AxiMaster.WIDTH_KIND[field] == "size":
                width = 3
            elif AxiMaster.WIDTH_KIND[field] == "burst":
                width = 2
            elif AxiMaster.WIDTH_KIND[field] == "cache":
                width = 4
            elif AxiMaster.WIDTH_KIND[field] == "prot":
                width = 3
            elif AxiMaster.WIDTH_KIND[field] == "resp":
                width = 2
            else:
                width = 1
            if width == 1:
                return f"logic core_{field};"
            return f"logic [{stringify(width - 1)}:0] core_{field};"

        return (
            "\n".join(map(stringify, [build_field(field) for field in AxiMaster.AXI_FIELDS]))
            + f"\nAXI_BUS #(.AXI_ADDR_WIDTH({address_width}), .AXI_DATA_WIDTH({data_width}), .AXI_ID_WIDTH({stringify(id_width)}), .AXI_USER_WIDTH(1)) master_core ();"
        )

    def adapter_instance(self, endpoint, adapter_module):
        return chomp(
            f"{stringify(adapter_module)} #(\n  .IdWidth({endpoint['id_width']}), .AddrWidth({stringify(endpoint.get('address_width', 32))}),\n  .DataWidth({endpoint['data_width']})\n) i_core_axi_adapter (\n  {stringify(self.adapter_connections())}, .axi(master_core)\n);\n"
        )

    def adapter_connections(self):

        def build_field_2(field):
            if field in AxiMaster.ADAPTER_OUTPUTS:
                direction = "o"
            else:
                direction = "i"
            return f"      .{field}_{stringify(direction)}(core_{field})"

        return ",\n".join(map(stringify, [build_field_2(field) for field in AxiMaster.AXI_FIELDS]))

    def wrapper_instance(
        self, endpoint, wrapper, integration, ports, axi_ports, clock, reset, interrupt_signal
    ):
        bindings = []
        bindings.append(f".{stringify(ports['clock'])}({clock})")
        bindings.append(f".{stringify(ports['reset'])}({stringify(reset)})")
        if "boot_addr" in ports:
            bindings.append(
                f".{stringify(ports['boot_addr'])}({stringify(self.sized_boot_address(integration))})"
            )
        if "hart_id" in ports:
            bindings.append(
                f".{stringify(ports['hart_id'])}({stringify(self.sized_constant(integration.get('widths', {}).get('hart_id', 1)))})"
            )
        if "external_irq" in ports:
            bindings.append(
                f".{stringify(ports['external_irq'])}({stringify(self.external_irq_expression(integration, interrupt_signal('external')))})"
            )
        if "software_irq" in ports:
            bindings.append(
                f".{stringify(ports['software_irq'])}({stringify(interrupt_signal('software'))}[0])"
            )
        if "timer_irq" in ports:
            bindings.append(
                f".{stringify(ports['timer_irq'])}({stringify(interrupt_signal('timer'))}[0])"
            )
        if "debug_req" in ports:
            bindings.append(f".{stringify(ports['debug_req'])}(1'b0)")
        for field in AxiMaster.AXI_FIELDS:
            bindings.append(f".{stringify(axi_ports[field])}(core_{field})")
        for port, value in items(integration.get("constants", {})):
            bindings.append(f".{port}({stringify(self.constant_literal(value))})")
        return chomp(
            "{} i_core (\n  {}\n);\n".format(
                stringify(wrapper), stringify(",\n          ".join(map(stringify, bindings)))
            )
        )

    def sized_boot_address(self, integration):
        width = integration.get("widths", {}).get("boot_addr", 32)
        if width == 32:
            return "boot_addr_i"
        if width < 32:
            return f"{width}'(boot_addr_i)"
        return f"{{{stringify(width - 32)}'b0, boot_addr_i}}"

    def external_irq_expression(self, integration, signal):
        width = integration.get("widths", {}).get("external_irq", 1)
        prefix = integration.get("external_irq_prefix_zeros", 0)
        remaining = difference(width, prefix)
        if remaining == 1:
            suffix = f"{signal}[0]"
        else:
            suffix = f"{signal}[{stringify(remaining - 1)}:0]"
        if prefix == 0:
            return suffix
        return f"{{{stringify(prefix)}'b0, {stringify(suffix)}}}"

    def sized_constant(self, width):
        return f"{width}'b0"

    def identifier(self, value, label):
        if not (
            isinstance(value, str)
            and match_pattern(value, re.compile("\\A[a-zA-Z_][a-zA-Z0-9_]*\\Z"))
        ):
            return self.fail_adapter(f"integration {label} must be a SystemVerilog identifier")

    def fail_adapter(self, message):
        raise diagnostics.Error(
            message,
            code="SOCGEN-E531",
            context="manifest AXI master adapter",
            hint="declare a flat_axi_master integration contract in the core implementation manifest",
        )
