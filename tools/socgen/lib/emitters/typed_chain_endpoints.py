"""Generate protocol, width and clock adapters on both sides of a fabric."""

import re

from socgen.lib.emitters.typed_chain_common import (
    axi_decl,
    clock_signal,
    fail_emit,
    integer,
    reset_signal,
)
from socgen.lib.support import (
    chomp,
    flat_map_values,
    has_value,
    match_pattern,
    stringify,
)

MASTER_CHAIN = """// Generated capability-driven ingress chain. Do not edit.
module socgen_{config}_master_{endpoint}_chain(
{ports}
);
{declarations}
{instances}
  initial $display("SOCGEN_TYPED_MASTER_CHAIN_PASS endpoint={endpoint} adapters={adapters}");
endmodule
"""


def emit_master(config_name, endpoint, plan, fabric):
    id_ = plan["id"]
    protocol = stringify(endpoint["protocol"])
    width = integer(endpoint["data_width"], f"master {stringify(id_)} width")
    endpoint_id = integer(endpoint["id_width"], f"master {stringify(id_)} ID width")
    local_id = fabric["local_id_width"]
    fabric_width = fabric["data_width"]
    chain = plan["ingress_adapters"]
    performance = endpoint["resolved_performance"]
    ports = [
        "    input logic endpoint_clk_i",
        "    input logic endpoint_rst_ni",
        "    input logic fabric_clk_i",
        "    input logic fabric_rst_ni",
        "    OCN_AHB_LITE.Slave endpoint_ahb"
        if protocol == "ahb_lite"
        else "    AXI_BUS.Slave endpoint_axi",
        "    AXI_BUS.Master normalized_axi",
        "    output logic idle_o",
        "    output logic [31:0] protocol_error_count_o",
        "    output logic [31:0] axi_error_count_o",
        "    output logic [31:0] posted_axi_error_count_o",
        "    output logic posted_axi_error_sticky_o",
        "    output logic [5:0] posted_write_outstanding_o",
        "    output logic [31:0] cdc_command_high_water_o",
    ]
    declarations = []
    instances = []
    if protocol == "ahb_lite":
        source = None
    else:
        source = "endpoint_axi"
    current_width = width
    current_id = endpoint_id
    current_clock = "endpoint"
    stage = 0
    cdc_seen = False
    for adapter in [adapter for adapter in chain if adapter != "direct"]:
        if adapter == "axi_write_sanitizer":
            if protocol != "axi4":
                fail_emit(f"master {stringify(id_)} applies write sanitizer to {protocol}")
            signal = f"stage_axi_{stage}"
            declarations.append(axi_decl(signal, current_width, current_id))
            instances.append(
                chomp(
                    f"""ocn_axi_write_sanitizer #(
  .AddrWidth(32), .DataWidth({stringify(current_width)}), .IdWidth({stringify(current_id)}), .UserWidth(1)
) i_stage_{stage}_write_sanitizer (
  .clk_i({stringify(clock_signal(current_clock))}), .rst_ni({stringify(reset_signal(current_clock))}),
  .upstream_axi({stringify(source)}), .downstream_axi({signal}));
"""
                )
            )
            source = signal
        elif adapter == "ahb_lite_to_axi32":
            if protocol != "ahb_lite":
                fail_emit(f"master {stringify(id_)} applies AHB adapter to {protocol}")
            signal = f"stage_axi_{stage}"
            declarations.append(axi_decl(signal, 32, local_id))
            instances.append(
                chomp(
                    f"""ocn_ahb_lite_to_axi_master #(
  .AddrWidth(32), .DataWidth(32), .IdWidth({stringify(local_id)}), .SourceId({stringify(local_id)}'d{plan["index"]}),
  .EnableBurstCoalesce(1'b1),
  .PostedWriteEnable(1'b{stringify(1 if has_value(performance["posted_write_enable"]) else 0)}),
  .PostedCommandDepth({stringify(performance["posted_write_depth"])})
) i_stage_{stage}_ahb_to_axi (
  .clk_i(endpoint_clk_i), .rst_ni(endpoint_rst_ni), .enable_i(1'b1),
  .burst_coalesce_enable_i(1'b1), .counter_clear_i(1'b0), .ahb(endpoint_ahb), .axi({signal}),
  .idle_o, .protocol_error_count_o, .axi_error_count_o, .posted_axi_error_count_o,
  .posted_axi_error_sticky_o, .posted_write_outstanding_o
);
"""
                )
            )
            source = signal
            current_width = 32
            current_id = local_id
        elif adapter == "axi_width_upsizer_32_to_64":
            if current_width != 32:
                fail_emit(f"master {stringify(id_)} upsizer input is not 32-bit")
            signal = f"stage_axi_{stage}"
            declarations.append(axi_decl(signal, 64, current_id))
            instances.append(
                f"  ocn_axi_width_upsizer_32_to_64 #(.IdWidth({stringify(current_id)})) i_stage_{stage}_upsizer (\n    .clk_i({stringify(clock_signal(current_clock))}), .rst_ni({stringify(reset_signal(current_clock))}), .axi32({stringify(source)}), .axi64({signal}));"
            )
            source = signal
            current_width = 64
        elif match_pattern(adapter, re.compile("\\Aaxi_id_adapter_(\\d+)_to_(\\d+)\\Z")):
            in_id = int(re.Pattern.last_match(1) or 0)
            out_id = int(re.Pattern.last_match(2) or 0)
            if current_id != in_id:
                fail_emit(f"master {stringify(id_)} ID adapter input mismatch")
            signal = f"stage_axi_{stage}"
            declarations.append(axi_decl(signal, current_width, out_id))
            if out_id >= in_id:
                instances.append(
                    f"  ocn_axi_id_width_adapter #(.InIdWidth({stringify(in_id)}), .OutIdWidth({stringify(out_id)}), .DataWidth({stringify(current_width)})) i_stage_{stage}_id (\n    .axi_in({stringify(source)}), .axi_out({signal}));"
                )
            else:
                max_unique_ids = min([1 << out_id, 32])
                instances.append(
                    f"  ocn_axi_id_remap #(.InIdWidth({stringify(in_id)}), .OutIdWidth({stringify(out_id)}), .DataWidth({stringify(current_width)}), .MaxUniqueIds({stringify(max_unique_ids)})) i_stage_{stage}_id_remap (\n    .clk_i({stringify(clock_signal(current_clock))}), .rst_ni({stringify(reset_signal(current_clock))}), .axi_in({stringify(source)}), .axi_out({signal}));"
                )
            source = signal
            current_id = out_id
        elif adapter == "axi_ingress_cdc":
            signal = f"stage_axi_{stage}"
            declarations.append(axi_decl(signal, current_width, current_id))
            instances.append(
                chomp(
                    f"""ocn_axi_ingress_cdc #(
  .IdWidth({stringify(current_id)}), .DataWidth({stringify(current_width)}),
  .LogDepth({stringify(performance["cdc_log_depth"])}),
  .SyncStages({stringify(performance["cdc_sync_stages"])})
) i_stage_{stage}_cdc (
  .src_clk_i(endpoint_clk_i), .src_rst_ni(endpoint_rst_ni), .counter_clear_i(1'b0),
  .src_axi({stringify(source)}), .fabric_clk_i(fabric_clk_i), .fabric_rst_ni(fabric_rst_ni),
  .fabric_axi({signal}), .command_fifo_hwm_o(cdc_command_high_water_o),
  .source_wait_cycles_o(), .destination_command_wait_cycles_o(),
  .destination_response_wait_cycles_o(), .destination_clock_active_o(),
  .destination_clear_pending_o(), .overflow_sticky_o());
"""
                )
            )
            cdc_seen = True
            source = signal
            current_clock = "fabric"
        elif adapter == "axi_register_slice":
            signal = f"stage_axi_{stage}"
            declarations.append(axi_decl(signal, current_width, current_id))
            instances.append(
                f"  axi_cut_intf #(.BYPASS(1'b0), .ADDR_WIDTH(32), .DATA_WIDTH({stringify(current_width)}), .ID_WIDTH({stringify(current_id)}), .USER_WIDTH(1)) i_stage_{stage}_slice (\n    .clk_i({stringify(clock_signal(current_clock))}), .rst_ni({stringify(reset_signal(current_clock))}), .in({stringify(source)}), .out({signal}));"
            )
            source = signal
        else:
            fail_emit(
                f"master {stringify(id_)} has unsupported emitted adapter {stringify(adapter)}"
            )
        stage = stage + 1
    if not (source and current_width == fabric_width and (current_id == local_id)):
        fail_emit(f"master {stringify(id_)} chain does not reach normalized AXI")
    if protocol != "ahb_lite":
        instances.append(
            """  assign idle_o = 1'b1;
  assign protocol_error_count_o = '0;
  assign axi_error_count_o = '0;
  assign posted_axi_error_count_o = '0;
  assign posted_axi_error_sticky_o = 1'b0;
  assign posted_write_outstanding_o = '0;"""
        )
    if not has_value(cdc_seen):
        instances.append("  assign cdc_command_high_water_o = '0;")
    instances.append(f"  `AXI_ASSIGN(normalized_axi, {stringify(source)})")
    return MASTER_CHAIN.format(
        config=stringify(config_name),
        endpoint=stringify(id_),
        ports=",\n".join(map(stringify, ports)),
        declarations="\n".join(map(stringify, declarations)),
        instances="\n".join(map(stringify, instances)),
        adapters="|".join(map(stringify, chain)),
    )


TARGET_CHAIN = """// Generated capability-driven target chain. Do not edit.
module socgen_{config}_target_{endpoint}_chain(
{ports}
);
{declarations}
{instances}
  initial $display("SOCGEN_TYPED_TARGET_CHAIN_PASS endpoint={endpoint} adapters={adapters}");
endmodule
"""


def emit_target(config_name, endpoint, plan, fabric, regions, island=None, peripherals=None):
    if peripherals is None:
        peripherals = []
    id_ = plan["id"]
    protocol = stringify(endpoint["protocol"])
    endpoint_width = integer(endpoint["data_width"], f"target {stringify(id_)} width")
    endpoint_id = integer(endpoint.get("id_width", 0), f"target {stringify(id_)} ID width")
    fabric_width = fabric["data_width"]
    target_id = fabric["target_id_width"]
    chain = plan["target_adapters"]
    performance = endpoint["resolved_performance"]
    if island and (not island["windows"]):
        island = {
            **island,
            **{"windows": [{"start": region["start"], "end": region["end"]} for region in regions]},
        }
    if has_value(island):
        endpoint_suffix = f" [{stringify(len(island['peripherals']) - 1)}:0]"
    else:
        endpoint_suffix = ""
    if protocol == "axi4":
        endpoint_port = "    AXI_BUS.Master endpoint_axi"
    elif protocol == "ahb_lite":
        endpoint_port = "    OCN_AHB_LITE.Master endpoint_ahb"
    elif protocol == "apb3":
        endpoint_port = f"    OCN_APB3.Master endpoint_apb{stringify(endpoint_suffix)}"
    elif protocol == "apb4":
        endpoint_port = f"    APB.Master endpoint_apb{stringify(endpoint_suffix)}"
    else:
        endpoint_port = fail_emit(f"target {stringify(id_)} has unsupported protocol {protocol}")
    ports = [
        "    input logic fabric_clk_i",
        "    input logic fabric_rst_ni",
        "    input logic endpoint_clk_i",
        "    input logic endpoint_rst_ni",
        "    AXI_BUS.Slave normalized_axi",
        endpoint_port,
        "    output logic [31:0] cdc_command_high_water_o",
        "    output logic [31:0] queue_high_water_o",
    ]
    declarations = []
    instances = []
    source = "normalized_axi"
    current_width = fabric_width
    current_id = target_id
    current_clock = "fabric"
    stage = 0
    queue_seen = False
    cdc_seen = False
    range_start = min([region["start"] for region in regions]) or 0
    range_end = max([region["end"] for region in regions]) or 1 << 32
    for adapter in [adapter for adapter in chain if adapter != "direct"]:
        if adapter == "axi_target_cdc":
            signal = f"stage_axi_{stage}"
            declarations.append(axi_decl(signal, current_width, current_id))
            instances.append(
                chomp(
                    f"""ocn_axi_ingress_cdc #(
  .IdWidth({stringify(current_id)}), .DataWidth({stringify(current_width)}),
  .LogDepth({stringify(performance["cdc_log_depth"])}),
  .SyncStages({stringify(performance["cdc_sync_stages"])})
) i_stage_{stage}_cdc (
  .src_clk_i(fabric_clk_i), .src_rst_ni(fabric_rst_ni), .counter_clear_i(1'b0),
  .src_axi({stringify(source)}), .fabric_clk_i(endpoint_clk_i), .fabric_rst_ni(endpoint_rst_ni),
  .fabric_axi({signal}), .command_fifo_hwm_o(cdc_command_high_water_o),
  .source_wait_cycles_o(), .destination_command_wait_cycles_o(),
  .destination_response_wait_cycles_o(), .destination_clock_active_o(),
  .destination_clear_pending_o(), .overflow_sticky_o());
"""
                )
            )
            cdc_seen = True
            source = signal
            current_clock = "endpoint"
        elif adapter == "axi_register_slice":
            signal = f"stage_axi_{stage}"
            declarations.append(axi_decl(signal, current_width, current_id))
            instances.append(
                f"  axi_cut_intf #(.BYPASS(1'b0), .ADDR_WIDTH(32), .DATA_WIDTH({stringify(current_width)}), .ID_WIDTH({stringify(current_id)}), .USER_WIDTH(1)) i_stage_{stage}_slice (\n    .clk_i({stringify(clock_signal(current_clock))}), .rst_ni({stringify(reset_signal(current_clock))}), .in({stringify(source)}), .out({signal}));"
            )
            source = signal
        elif adapter == "axi_b_response_slice":
            signal = f"stage_axi_{stage}"
            declarations.append(axi_decl(signal, current_width, current_id))
            instances.append(
                f"  axi_cut_intf #(.BYPASS(1'b0), .BYPASS_AW(1'b1), .BYPASS_W(1'b1), .BYPASS_AR(1'b1), .BYPASS_R(1'b1), .ADDR_WIDTH(32), .DATA_WIDTH({stringify(current_width)}), .ID_WIDTH({stringify(current_id)}), .USER_WIDTH(1)) i_stage_{stage}_b_slice (\n    .clk_i({stringify(clock_signal(current_clock))}), .rst_ni({stringify(reset_signal(current_clock))}), .in({stringify(source)}), .out({signal}));"
            )
            source = signal
        elif adapter == "axi_transaction_fifo":
            signal = f"stage_axi_{stage}"
            declarations.append(axi_decl(signal, current_width, current_id))
            instances.append(
                f"  ocn_axi_transaction_fifo #(.DataWidth({stringify(current_width)}), .IdWidth({stringify(current_id)}), .Depth({stringify(performance['queue_depth'])})) i_stage_{stage}_queue (\n    .clk_i({stringify(clock_signal(current_clock))}), .rst_ni({stringify(reset_signal(current_clock))}), .axi_in({stringify(source)}), .axi_out({signal}), .command_high_water_o(queue_high_water_o));"
            )
            queue_seen = True
            source = signal
        elif adapter == "axi_burst_limiter":
            signal = f"stage_axi_{stage}"
            declarations.append(axi_decl(signal, current_width, current_id))
            max_beats = int(plan["capabilities"]["max_burst_length"] or 0)
            if "axi_width_downsizer_64_to_32" in chain and current_width > endpoint_width:
                max_beats = min([max_beats, 256 // (current_width // endpoint_width)])
            max_len = max([max_beats - 1, 0])
            instances.append(
                f"  ocn_axi_burst_limit #(.IdWidth({stringify(current_id)}), .DataWidth({stringify(current_width)}), .MaxLen(8'd{stringify(max_len)}), .CutPath(1'b1), .CutMonitorPath(1'b1)) i_stage_{stage}_limit (\n    .clk_i({stringify(clock_signal(current_clock))}), .rst_ni({stringify(reset_signal(current_clock))}), .axi_in({stringify(source)}), .axi_out({signal}));"
            )
            source = signal
        elif adapter == "axi_burst_splitter":
            pass
        elif adapter == "axi_width_downsizer_64_to_32":
            if current_width != 64:
                fail_emit(f"target {stringify(id_)} downsizer input is not 64-bit")
            signal = f"stage_axi_{stage}"
            declarations.append(axi_decl(signal, 32, current_id))
            if has_value(fabric.get("narrow_read_duplicate_lanes", False)):
                duplicate_lanes = "1'b1"
            else:
                duplicate_lanes = "1'b0"
            instances.append(
                f"  ocn_axi_width_downsizer_64_to_32 #(.IdWidth({stringify(current_id)}), .NarrowReadDuplicateLanes({stringify(duplicate_lanes)})) i_stage_{stage}_down (\n    .clk_i({stringify(clock_signal(current_clock))}), .rst_ni({stringify(reset_signal(current_clock))}), .axi64({stringify(source)}), .axi32({signal}));"
            )
            source = signal
            current_width = 32
        elif match_pattern(adapter, re.compile("\\Aaxi_id_adapter_(\\d+)_to_(\\d+)\\Z")):
            in_id = int(re.Pattern.last_match(1) or 0)
            out_id = int(re.Pattern.last_match(2) or 0)
            if current_id != in_id:
                fail_emit(f"target {stringify(id_)} ID adapter input mismatch")
            signal = f"stage_axi_{stage}"
            declarations.append(axi_decl(signal, current_width, out_id))
            if out_id >= in_id:
                instances.append(
                    f"  ocn_axi_id_width_adapter #(.InIdWidth({stringify(in_id)}), .OutIdWidth({stringify(out_id)}), .DataWidth({stringify(current_width)})) i_stage_{stage}_id (\n    .axi_in({stringify(source)}), .axi_out({signal}));"
                )
            else:
                max_unique_ids = min([1 << out_id, 32])
                instances.append(
                    f"  ocn_axi_id_remap #(.InIdWidth({stringify(in_id)}), .OutIdWidth({stringify(out_id)}), .DataWidth({stringify(current_width)}), .MaxUniqueIds({stringify(max_unique_ids)})) i_stage_{stage}_id_remap (\n    .clk_i({stringify(clock_signal(current_clock))}), .rst_ni({stringify(reset_signal(current_clock))}), .axi_in({stringify(source)}), .axi_out({signal}));"
                )
            source = signal
            current_id = out_id
        elif adapter == "axi_to_ahb_lite":
            instances.append(
                f"  ocn_axi_to_ahb_lite #(.DataWidth({stringify(current_width)}), .IdWidth({stringify(current_id)})) i_stage_{stage}_ahb (\n    .clk_i({stringify(clock_signal(current_clock))}), .rst_ni({stringify(reset_signal(current_clock))}), .axi({stringify(source)}), .ahb(endpoint_ahb));"
            )
            source = None
        elif adapter == "axi_to_axi_lite":
            signal = f"stage_lite_{stage}"
            declarations.append(
                f"  AXI_LITE #(.AXI_ADDR_WIDTH(32), .AXI_DATA_WIDTH(32)) {signal} ();"
            )
            instances.append(
                chomp(
                    f"""ocn_axi_to_axi_lite_single #(
  .IdWidth({stringify(current_id)}), .EnforceBurstRange(1'b1),
  .TargetStartAddr(32'h{stringify("%08x" % (range_start,))}), .TargetEndAddr(32'h{stringify("%08x" % (range_end,))})
) i_stage_{stage}_lite (
  .clk_i({stringify(clock_signal(current_clock))}), .rst_ni({stringify(reset_signal(current_clock))}),
  .axi({stringify(source)}), .axi_lite({signal}));
"""
                )
            )
            source = signal
        elif adapter == "axi_lite_to_apb4_cdc":
            if has_value(island):
                declarations.append(island_maps(island, peripherals))
                instances.append(
                    multislave_apb_instance(
                        "apb4",
                        stage,
                        source,
                        current_clock,
                        island,
                        peripherals,
                        performance["cdc_log_depth"],
                    )
                )
            else:
                declarations.append(
                    f"  typedef axi_pkg::xbar_rule_32_t rule_t;\n  localparam rule_t [0:0] EndpointMap = '{{'{{idx: 0, start_addr: 32'h{stringify('%08x' % (range_start,))}, end_addr: 32'h{stringify('%08x' % (range_end,))}}}}};"
                )
                instances.append(
                    f"""  ocn_axi_lite_apb4_cdc_island #(.CdcLogDepth({stringify(performance["cdc_log_depth"])}), .rule_t(rule_t)) i_stage_{stage}_apb4 (
    .fabric_clk_i({stringify(clock_signal(current_clock))}), .fabric_rst_ni({stringify(reset_signal(current_clock))}), .axi_lite({stringify(source)}),
    .periph_clk_i(endpoint_clk_i), .periph_rst_ni(endpoint_rst_ni), .apb_target(endpoint_apb), .addr_map_i(EndpointMap));"""
                )
            source = None
        elif adapter == "axi_lite_to_apb3_cdc":
            if has_value(island):
                declarations.append(island_maps(island, peripherals))
                instances.append(
                    multislave_apb_instance(
                        "apb3",
                        stage,
                        source,
                        current_clock,
                        island,
                        peripherals,
                        performance["cdc_log_depth"],
                    )
                )
            else:
                declarations.append(
                    f"""  typedef axi_pkg::xbar_rule_32_t rule_t;
  localparam rule_t [0:0] EndpointMap = '{{'{{idx: 0, start_addr: 32'h{stringify("%08x" % (range_start,))}, end_addr: 32'h{stringify("%08x" % (range_end,))}}}}};
  OCN_APB3 #(.ADDR_WIDTH(32), .DATA_WIDTH(32)) endpoint_targets [0:0] ();"""
                )
                instances.append(
                    chomp(
                        f"""ocn_axi_lite_apb3_multislave_cdc_island #(
  .NumTargets(1), .NumAddrRules(1), .NumIslandAddrRules(1),
  .CdcLogDepth({stringify(performance["cdc_log_depth"])}), .rule_t(rule_t)
) i_stage_{stage}_apb3 (
  .fabric_clk_i({stringify(clock_signal(current_clock))}), .fabric_rst_ni({stringify(reset_signal(current_clock))}),
  .axi_lite({stringify(source)}), .periph_clk_i(endpoint_clk_i), .periph_rst_ni(endpoint_rst_ni),
  .counter_clear_i(1'b0), .apb_targets(endpoint_targets),
  .island_addr_map_i(EndpointMap), .local_addr_map_i(EndpointMap),
  .request_count_o(), .error_count_o(), .local_miss_count_o(), .timeout_count_o());
assign endpoint_apb.paddr = endpoint_targets[0].paddr;
assign endpoint_apb.psel = endpoint_targets[0].psel;
assign endpoint_apb.penable = endpoint_targets[0].penable;
assign endpoint_apb.pwrite = endpoint_targets[0].pwrite;
assign endpoint_apb.pwdata = endpoint_targets[0].pwdata;
assign endpoint_targets[0].prdata = endpoint_apb.prdata;
assign endpoint_targets[0].pready = endpoint_apb.pready;
assign endpoint_targets[0].pslverr = endpoint_apb.pslverr;
"""
                    )
                )
            source = None
        else:
            fail_emit(
                f"target {stringify(id_)} has unsupported emitted adapter {stringify(adapter)}"
            )
        stage = stage + 1
    if protocol == "axi4":
        if not (source and current_width == endpoint_width and (current_id == endpoint_id)):
            fail_emit(f"target {stringify(id_)} chain does not reach endpoint AXI")
        instances.append(f"  `AXI_ASSIGN(endpoint_axi, {stringify(source)})")
    elif has_value(source):
        fail_emit(f"target {stringify(id_)} chain did not terminate at {protocol}")
    if not has_value(queue_seen):
        instances.append("  assign queue_high_water_o = '0;")
    if not has_value(cdc_seen):
        instances.append("  assign cdc_command_high_water_o = '0;")
    return TARGET_CHAIN.format(
        config=stringify(config_name),
        endpoint=stringify(id_),
        ports=",\n".join(map(stringify, ports)),
        declarations="\n".join(map(stringify, declarations)),
        instances="\n".join(map(stringify, instances)),
        adapters="|".join(map(stringify, chain)),
    )


def island_maps(island, peripherals):
    windows = island["windows"]
    names = island["peripherals"]
    if not windows:
        fail_emit(f"island {island['name']} has no global window")
    if not names:
        fail_emit(f"island {island['name']} has no peripheral")
    if len(peripherals) != len(names):
        fail_emit(f"island {island['name']} peripheral map is incomplete")
    island_rules = [
        f"'{{idx: 0, start_addr: 32'h{stringify('%08x' % (window['start'],))}, end_addr: 32'h{stringify('%08x' % (window['end'],))}}}"
        for window in windows
    ]

    def build_local_rule(peripheral, index):
        primary = f"'{{idx: {index}, start_addr: 32'h{stringify('%08x' % (peripheral['start'],))}, end_addr: 32'h{stringify('%08x' % (peripheral['end'],))}}}"
        aliases = [
            f"'{{idx: {index}, start_addr: 32'h{stringify('%08x' % (alias_entry['start'],))}, end_addr: 32'h{stringify('%08x' % (alias_entry['end'],))}}}"
            for alias_entry in peripheral.get("aliases", [])
        ]
        return [primary, *aliases]

    local_rules = flat_map_values(
        build_local_rule(peripheral, index) for index, peripheral in enumerate(peripherals)
    )
    return chomp(
        f"""typedef axi_pkg::xbar_rule_32_t rule_t;
localparam rule_t [{stringify(len(windows) - 1)}:0] IslandMap = '{{{stringify(", ".join(map(stringify, island_rules)))}}};
localparam rule_t [{stringify(len(local_rules) - 1)}:0] LocalMap = '{{{stringify(", ".join(map(stringify, local_rules)))}}};
"""
    )


def multislave_apb_instance(
    protocol, stage, source, current_clock, island, peripherals, cdc_log_depth
):
    count = len(island["peripherals"])
    windows = len(island["windows"])
    rules = sum(1 + len(peripheral.get("aliases", [])) for peripheral in peripherals)
    module_name = f"ocn_axi_lite_{protocol}_multislave_cdc_island"
    return chomp(
        f"""{module_name} #(
  .NumTargets({count}), .NumAddrRules({stringify(rules)}), .NumIslandAddrRules({stringify(windows)}),
  .CdcLogDepth({stringify(cdc_log_depth)}), .rule_t(rule_t)
) i_stage_{stage}_{protocol} (
  .fabric_clk_i({stringify(clock_signal(current_clock))}), .fabric_rst_ni({stringify(reset_signal(current_clock))}),
  .axi_lite({stringify(source)}), .periph_clk_i(endpoint_clk_i), .periph_rst_ni(endpoint_rst_ni),
  .counter_clear_i(1'b0), .apb_targets(endpoint_apb),
  .island_addr_map_i(IslandMap), .local_addr_map_i(LocalMap),
  .request_count_o(), .error_count_o(), .local_miss_count_o(), .timeout_count_o());
"""
    )
