import socgen.lib.emitters.interrupt_router_emitter as interrupt_router_emitter
from socgen.lib.support import (
    chomp,
    enumerate_values,
    flat_map_values,
    has_value,
    lookup,
    stringify,
    unique,
)


class Error(Exception):
    pass


def emit(*, links, fragments, clock_resolver=None, reset_resolver=None):
    try:
        if not clock_resolver:
            clock_resolver = clock
        if not reset_resolver:
            reset_resolver = reset
        endpoint_list = flat_map_values(element.sideband_endpoints for element in fragments)
        endpoint_names = [entry["name"] for entry in endpoint_list]
        if len(unique(endpoint_names)) != len(endpoint_names):
            fail_emit("sideband endpoint names contain duplicates")
        endpoints = {entry["name"]: entry for entry in endpoint_list}
        driven_sinks = []
        connected_sources = []
        declarations = []

        def render_instance(link, index):
            source = lookup(endpoints, link["from"])
            sink = lookup(endpoints, link["to"])
            if not has_value(source):
                fail_emit(f"missing sideband source {stringify(link.get('from'))}")
            if not has_value(sink):
                fail_emit(f"missing sideband sink {stringify(link.get('to'))}")
            if source.get("direction") != "source":
                fail_emit(f"sideband source {stringify(link.get('from'))} has wrong direction")
            if sink.get("direction") != "sink":
                fail_emit(f"sideband sink {stringify(link.get('to'))} has wrong direction")
            if not (
                source.get("kind") == link.get("kind") and sink.get("kind") == link.get("kind")
            ):
                fail_emit(
                    f"sideband kind {stringify(link.get('kind'))} does not match its endpoints"
                )
            if link.get("to") in driven_sinks:
                fail_emit(f"sideband sink {stringify(link.get('to'))} has multiple drivers")
            if link.get("from") in connected_sources:
                fail_emit(f"sideband source {stringify(link.get('from'))} has multiple sinks")
            driven_sinks.append(link.get("to"))
            connected_sources.append(link.get("from"))
            if source["clock_domain"] == sink["clock_domain"]:
                return chomp(
                    f"""assign {stringify(sink.get("request"))} = {stringify(source.get("request"))};
assign {stringify(sink.get("single"))} = {stringify(source.get("single"))};
assign {stringify(source.get("ack"))} = {stringify(sink.get("ack"))};
"""
                )
            req = f"sideband_req_{index}"
            single = f"sideband_single_{index}"
            declarations.append(f"  logic {stringify(req)}, {stringify(single)};")
            return chomp(
                f"""ocn_dma_req_ack_cdc i_sideband_{index}_cdc (
  .src_clk_i({stringify(clock_resolver(source.get("clock_domain")))}),
  .src_rst_ni({stringify(reset_resolver(source.get("clock_domain")))}),
  .req_src_i({stringify(source.get("request"))}), .single_src_i({stringify(source.get("single"))}), .ack_src_o({stringify(source.get("ack"))}),
  .dst_clk_i({stringify(clock_resolver(sink.get("clock_domain")))}),
  .dst_rst_ni({stringify(reset_resolver(sink.get("clock_domain")))}),
  .req_dst_o({stringify(req)}), .single_dst_o({stringify(single)}), .ack_dst_i({stringify(sink.get("ack"))})
);
assign {stringify(sink.get("request"))} = {stringify(req)};
assign {stringify(sink.get("single"))} = {stringify(single)};
"""
            )

        instances = [render_instance(link, index) for (link, index) in enumerate_values(links)]

        def render_sink_default(sink):
            if sink.get("name") in driven_sinks:
                return []
            return [
                f"  assign {stringify(sink.get('request'))} = 1'b0;",
                f"  assign {stringify(sink.get('single'))} = 1'b0;",
            ]

        sink_defaults = flat_map_values(
            render_sink_default(sink)
            for sink in [
                entry for entry in list(endpoints.values()) if entry.get("direction") == "sink"
            ]
        )
        source_defaults = [
            entry
            for entry in (
                f"  assign {stringify(source.get('ack'))} = 1'b0;"
                if source.get("name") not in connected_sources
                else None
                for source in [
                    entry
                    for entry in list(endpoints.values())
                    if entry.get("direction") == "source"
                ]
            )
            if entry is not None and entry is not False
        ]
        return {
            "declarations": declarations,
            "instances": instances + sink_defaults + source_defaults,
        }
    except KeyError as error:
        return fail_emit(f"sideband link is missing {stringify(error.args[0])}")


def clock(domain):
    return interrupt_router_emitter.clock_signal(domain)


def reset(domain):
    return interrupt_router_emitter.reset_signal(domain)


def fail_emit(message):
    raise Error(message)
