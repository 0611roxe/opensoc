import copy
import re
import unittest

import socgen.lib.contracts.connection_graph as connection_graph
from socgen.lib.support import as_dict, is_frozen, lookup, match_pattern, stringify
from socgen.tests.helpers import Fragment, MasterFragment


class TestConnectionGraph(unittest.TestCase):
    def test_contract(self):

        def expect_graph(label, contains, callback=None):
            try:
                callback()
                return self.fail(f"{label} unexpectedly passed")
            except connection_graph.Error as error:
                if contains not in stringify(error):
                    return self.fail(f"{label} diagnostic mismatch: {error}")

        def provider(
            name,
            type_,
            *,
            bus,
            interrupts=None,
            initiators=None,
            sidebands=None,
            external_ports=None,
        ):
            if external_ports is None:
                external_ports = []
            if sidebands is None:
                sidebands = []
            if initiators is None:
                initiators = []
            if interrupts is None:
                interrupts = []
            return Fragment(
                fragment_abi=2,
                adapter=stringify(type_),
                adapter_abi=1,
                instance_name=name,
                provider_type=type_,
                provider_variant=f"{stringify(type_)}_rtl",
                bus_endpoints=[bus],
                interrupt_outputs=interrupts,
                initiator_endpoints=initiators,
                sideband_endpoints=sidebands,
                external_ports=external_ports,
            )

        def master(bus):
            return MasterFragment(
                fragment_abi=2,
                adapter="core",
                adapter_abi=1,
                instance_name="core",
                provider_type="core",
                provider_variant="core_rtl",
                top_suffix="design_top",
                master_signal="master_core",
                bus_endpoints=[bus],
            )

        axi = {
            "protocol": "axi4",
            "address_width": 32,
            "data_width": 32,
            "id_width": 5,
            "user_width": 1,
            "clock_domain": "fabric",
        }
        apb = {
            "protocol": "apb4",
            "address_width": 32,
            "data_width": 32,
            "id_width": 0,
            "clock_domain": "apb",
        }
        ir = {
            "masters": [{"name": "core", "endpoint": axi}],
            "targets": [{"name": "clint", "endpoint": axi}, {"name": "apb_sys", "endpoint": apb}],
            "interrupts": [{"name": "uart0_irq", "owner": "uart0", "source": 1}],
        }
        instances = [
            {"name": "clint", "target": "clint"},
            {"name": "plic", "target": "apb_sys", "local_index": 0},
            {"name": "uart0", "target": "apb_sys", "local_index": 1},
        ]
        clint_bus = {
            "name": "clint.bus",
            "direction": "target",
            "signal": "provider_clint",
            "target": "clint",
            "required": True,
            **axi,
        }
        plic_bus = {
            "name": "plic.bus",
            "direction": "target",
            "signal": "provider_apb_sys[0]",
            "target": "apb_sys",
            "local_index": 0,
            "required": True,
            **apb,
        }
        uart_bus = {
            "name": "uart0.bus",
            "direction": "target",
            "signal": "provider_apb_sys[1]",
            "target": "apb_sys",
            "local_index": 1,
            "required": True,
            **apb,
        }
        timer_irq = {
            "name": "clint.timer",
            "role": "cpu_local",
            "cpu_role": "timer",
            "signal": "timer_irq_o",
            "width": 1,
        }
        software_irq = {
            "name": "clint.software",
            "role": "cpu_local",
            "cpu_role": "software",
            "signal": "software_irq_o",
            "width": 1,
        }
        external_irq = {
            "name": "plic.external",
            "role": "cpu_target",
            "cpu_role": "external",
            "signal": "external_irq_o",
            "width": 1,
        }
        uart_irq = {
            "name": "uart0.irq",
            "role": "plic_source",
            "signal": "irq_uart0",
            "sources": [1],
            "source_domain": "apb",
        }
        fragments = [
            provider("clint", "clint", bus=clint_bus, interrupts=[timer_irq, software_irq]),
            provider("plic", "plic", bus=plic_bus, interrupts=[external_irq]),
            provider("uart0", "uart", bus=uart_bus, interrupts=[uart_irq]),
        ]
        core_bus = {
            "name": "core.bus",
            "direction": "external_initiator",
            "signal": "master_core",
            "required": True,
            **axi,
        }
        master_fragment = master(core_bus)
        graph = connection_graph.build(
            ir=ir, instances=instances, fragments=fragments, master_fragment=master_fragment
        )
        if len(graph["bus_connections"]) != 3:
            self.fail("connection graph bus count mismatch")
        if len(graph["interrupt_connections"]) != 4:
            self.fail("connection graph IRQ count mismatch")
        if not match_pattern(graph["sha256"], re.compile("\\A[0-9a-f]{64}\\Z")):
            self.fail("connection graph hash is malformed")
        if not (is_frozen(graph) and is_frozen(graph["bus_connections"])):
            self.fail("connection graph is not deeply frozen")
        negative_count = 0

        def build_negative(label, contains, callback):
            nonlocal negative_count
            negative_count = negative_count + 1
            return expect_graph(label, contains, callback=callback)

        negative = build_negative

        def build_build(
            test_ir=ir,
            test_instances=instances,
            test_fragments=fragments,
            test_master=master_fragment,
            links=None,
        ):
            if links is None:
                links = []
            return connection_graph.build(
                ir=test_ir,
                instances=test_instances,
                fragments=test_fragments,
                master_fragment=test_master,
                sideband_links=links,
            )

        build = build_build

        def check_instance_set():
            return build(test_instances=instances[1:])

        negative("instance set", "instance set", callback=check_instance_set)

        def check_duplicate_fragment():
            return build(test_fragments=fragments + [lookup(fragments, -1)])

        negative(
            "duplicate fragment", "duplicate provider fragment", callback=check_duplicate_fragment
        )

        def check_missing_provider_bus():

            def mutate_fragment(fragment):
                return Fragment(
                    **{
                        **{element: item for (element, item) in as_dict(fragment).items()},
                        **{"bus_endpoints": []},
                    }
                )

            return build(
                test_fragments=fragments[0 : 0 + 2]
                + [mutate_fragment(provider("uart0", "uart", bus=uart_bus, interrupts=[uart_irq]))]
            )

        negative(
            "missing provider bus", "exactly one target bus", callback=check_missing_provider_bus
        )

        def check_bus_direction():
            changed = provider(
                "uart0",
                "uart",
                bus={**uart_bus, **{"direction": "external_target"}},
                interrupts=[uart_irq],
            )
            return build(test_fragments=fragments[0 : 0 + 2] + [changed])

        negative("bus direction", "direction must be target", callback=check_bus_direction)

        def check_bus_target():
            changed = provider(
                "uart0", "uart", bus={**uart_bus, **{"target": "clint"}}, interrupts=[uart_irq]
            )
            return build(test_fragments=fragments[0 : 0 + 2] + [changed])

        negative("bus target", "bus target mismatch", callback=check_bus_target)

        def check_unknown_target():
            changed_instance = {**lookup(instances, -1), **{"target": "missing"}}
            changed = provider(
                "uart0", "uart", bus={**uart_bus, **{"target": "missing"}}, interrupts=[uart_irq]
            )
            return build(
                test_instances=instances[0 : 0 + 2] + [changed_instance],
                test_fragments=fragments[0 : 0 + 2] + [changed],
            )

        negative("unknown target", "unknown target", callback=check_unknown_target)

        def check_target_protocol():
            changed = provider(
                "uart0", "uart", bus={**uart_bus, **{"protocol": "apb3"}}, interrupts=[uart_irq]
            )
            return build(test_fragments=fragments[0 : 0 + 2] + [changed])

        negative("target protocol", "protocol mismatch", callback=check_target_protocol)

        def check_local_index():
            changed = provider(
                "uart0", "uart", bus={**uart_bus, **{"local_index": 2}}, interrupts=[uart_irq]
            )
            return build(test_fragments=fragments[0 : 0 + 2] + [changed])

        negative("local index", "local index mismatch", callback=check_local_index)

        def check_duplicate_bus_signal():
            changed = provider(
                "uart0",
                "uart",
                bus={**uart_bus, **{"signal": plic_bus["signal"]}},
                interrupts=[uart_irq],
            )
            return build(test_fragments=fragments[0 : 0 + 2] + [changed])

        negative("duplicate bus signal", "multiple instances", callback=check_duplicate_bus_signal)
        ir_with_dma = copy.deepcopy(ir)
        ir_with_dma.get("masters").append(
            {
                "name": "dma0",
                "endpoint": {
                    "protocol": "ahb_lite",
                    "data_width": 32,
                    "id_width": 0,
                    "clock_domain": "ahb",
                },
            }
        )

        def check_initiator_set():
            return build(test_ir=ir_with_dma)

        negative("initiator set", "initiator master set", callback=check_initiator_set)
        dma_endpoint = {"name": "dma0", "protocol": "axi4", "clock_domain": "ahb"}
        changed_uart = provider(
            "uart0", "uart", bus=uart_bus, interrupts=[uart_irq], initiators=[dma_endpoint]
        )

        def check_initiator_protocol():
            return build(test_ir=ir_with_dma, test_fragments=fragments[0 : 0 + 2] + [changed_uart])

        negative("initiator protocol", "protocol mismatch", callback=check_initiator_protocol)

        def check_master_identity():
            changed = MasterFragment(
                fragment_abi=2,
                adapter="core",
                adapter_abi=1,
                instance_name="cpu0",
                provider_type="core",
                provider_variant="core_rtl",
                top_suffix="design_top",
                master_signal="master_core",
                bus_endpoints=[core_bus],
            )
            return build(test_master=changed)

        negative("master identity", "identity must match core", callback=check_master_identity)

        def check_master_endpoint_count():
            changed = MasterFragment(
                fragment_abi=2,
                adapter="core",
                adapter_abi=1,
                instance_name="core",
                provider_type="core",
                provider_variant="core_rtl",
                top_suffix="design_top",
                master_signal="master_core",
            )
            return build(test_master=changed)

        negative("master endpoint count", "exactly one bus", callback=check_master_endpoint_count)

        def check_master_direction():
            return build(test_master=master({**core_bus, **{"direction": "target"}}))

        negative("master direction", "direction must be initiator", callback=check_master_direction)

        def check_master_signal():
            return build(test_master=master({**core_bus, **{"signal": "wrong_master"}}))

        negative("master signal", "master_signal", callback=check_master_signal)

        def check_master_width():
            return build(test_master=master({**core_bus, **{"data_width": 64}}))

        negative("master width", "data_width mismatch", callback=check_master_width)
        duplicate_irq_plic = provider(
            "plic", "plic", bus=plic_bus, interrupts=[external_irq, uart_irq]
        )

        def check_duplicate_irq_name():
            return build(
                test_fragments=[lookup(fragments, 0), duplicate_irq_plic, lookup(fragments, -1)]
            )

        negative("duplicate IRQ name", "duplicate names", callback=check_duplicate_irq_name)
        second_source = {**uart_irq, **{"name": "plic.source_copy"}}
        duplicate_source_plic = provider(
            "plic", "plic", bus=plic_bus, interrupts=[external_irq, second_source]
        )

        def check_duplicate_irq_source():
            return build(
                test_fragments=[lookup(fragments, 0), duplicate_source_plic, lookup(fragments, -1)]
            )

        negative(
            "duplicate IRQ source", "duplicate source IDs", callback=check_duplicate_irq_source
        )

        def check_resolved_irq_set():
            return build(
                test_ir={**ir, **{"interrupts": [{"name": "other", "owner": "uart0", "source": 2}]}}
            )

        negative("resolved IRQ set", "does not match resolved", callback=check_resolved_irq_set)
        plic_without_external = provider("plic", "plic", bus=plic_bus)

        def check_missing_cpu_irq_role():
            return build(
                test_fragments=[lookup(fragments, 0), plic_without_external, lookup(fragments, -1)]
            )

        negative(
            "missing CPU IRQ role", "external CPU interrupt", callback=check_missing_cpu_irq_role
        )
        extra_external = provider(
            "uart0",
            "uart",
            bus=uart_bus,
            interrupts=[uart_irq, {**external_irq, **{"name": "uart0.external"}}],
        )

        def check_duplicate_cpu_irq_role():
            return build(test_fragments=fragments[0 : 0 + 2] + [extra_external])

        negative(
            "duplicate CPU IRQ role",
            "external CPU interrupt",
            callback=check_duplicate_cpu_irq_role,
        )
        source = {
            "name": "uart0.req",
            "kind": "dma_request",
            "direction": "source",
            "request": "uart_req",
            "ack": "uart_ack",
            "clock_domain": "apb",
            "required": True,
        }
        sink = {
            "name": "plic.sink",
            "kind": "dma_request",
            "direction": "sink",
            "request": "plic_req",
            "ack": "plic_ack",
            "clock_domain": "apb",
            "required": False,
        }
        side_uart = provider(
            "uart0", "uart", bus=uart_bus, interrupts=[uart_irq], sidebands=[source]
        )
        side_plic = provider(
            "plic", "plic", bus=plic_bus, interrupts=[external_irq], sidebands=[sink]
        )

        def check_required_sideband():
            return build(test_fragments=[lookup(fragments, 0), side_plic, side_uart])

        negative("required sideband", "is not connected", callback=check_required_sideband)

        def check_missing_sideband_source():
            return build(
                test_fragments=[lookup(fragments, 0), side_plic, side_uart],
                links=[{"kind": "dma_request", "from": "missing.req", "to": "plic.sink"}],
            )

        negative(
            "missing sideband source", "does not exist", callback=check_missing_sideband_source
        )

        def check_sideband_kind():
            return build(
                test_fragments=[lookup(fragments, 0), side_plic, side_uart],
                links=[{"kind": "other", "from": "uart0.req", "to": "plic.sink"}],
            )

        negative("sideband kind", "kind mismatch", callback=check_sideband_kind)
        conflict_plic = provider(
            "plic",
            "plic",
            bus=plic_bus,
            interrupts=[external_irq],
            external_ports=[{"name": "shared_pin", "direction": "input", "width": 1}],
        )
        conflict_uart = provider(
            "uart0",
            "uart",
            bus=uart_bus,
            interrupts=[uart_irq],
            external_ports=[{"name": "shared_pin", "direction": "output", "width": 1}],
        )

        def check_external_port_conflict():
            return build(test_fragments=[lookup(fragments, 0), conflict_plic, conflict_uart])

        negative(
            "external port conflict", "conflicting contracts", callback=check_external_port_conflict
        )
        print(
            f"SOCGEN_CONNECTION_GRAPH_PASS providers=3 buses=3 irqs=4 hash=1 frozen=1 negatives={stringify(negative_count)}"
        )
