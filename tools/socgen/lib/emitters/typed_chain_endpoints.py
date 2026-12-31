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


ID_ADAPTER = re.compile(r"axi_id_adapter_(\d+)_to_(\d+)")


def id_adapter(
    stage: int, source: str, signal: str, width: int, clock: str, in_id: int, out_id: int
) -> str:
    """Narrowing needs state to restore response IDs. Widening only extends requests."""
    params = f".InIdWidth({in_id}), .OutIdWidth({out_id}), .DataWidth({width})"
    bus = f".axi_in({source}), .axi_out({signal}));"
    if out_id >= in_id:
        return f"  ocn_axi_id_width_adapter #({params}) i_stage_{stage}_id (\n    {bus}"
    slots = 1 << min(out_id, 5)
    return (
        f"  ocn_axi_id_remap #({params}, .MaxUniqueIds({slots})) i_stage_{stage}_id_remap (\n"
        f"    .clk_i({clock_signal(clock)}), .rst_ni({reset_signal(clock)}), {bus}"
    )


def emit_master(config_name: str, endpoint: dict, plan: dict, fabric: dict) -> str:
    id_ = plan["id"]
    protocol = endpoint["protocol"]
    width = integer(endpoint["data_width"], f"master {id_} width")
    endpoint_id = integer(endpoint["id_width"], f"master {id_} ID width")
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
    source = None if protocol == "ahb_lite" else "endpoint_axi"
    current_width = width
    current_id = endpoint_id
    current_clock = "endpoint"
    cdc_seen = False
    for stage, adapter in enumerate(item for item in chain if item != "direct"):
        if adapter == "axi_write_sanitizer":
            if protocol != "axi4":
                fail_emit(f"master {id_} applies write sanitizer to {protocol}")
            signal = f"stage_axi_{stage}"
            declarations.append(axi_decl(signal, current_width, current_id))
            instances.append(
                chomp(
                    f"""ocn_axi_write_sanitizer #(
  .AddrWidth(32), .DataWidth({current_width}), .IdWidth({current_id}), .UserWidth(1)
) i_stage_{stage}_write_sanitizer (
  .clk_i({clock_signal(current_clock)}), .rst_ni({reset_signal(current_clock)}),
  .upstream_axi({source}), .downstream_axi({signal}));
"""
                )
            )
            source = signal
        elif adapter == "ahb_lite_to_axi32":
            if protocol != "ahb_lite":
                fail_emit(f"master {id_} applies AHB adapter to {protocol}")
            signal = f"stage_axi_{stage}"
            declarations.append(axi_decl(signal, 32, local_id))
            instances.append(
                chomp(
                    f"""ocn_ahb_lite_to_axi_master #(
  .AddrWidth(32), .DataWidth(32), .IdWidth({local_id}), .SourceId({local_id}'d{plan["index"]}),
  .EnableBurstCoalesce(1'b1),
  .PostedWriteEnable(1'b{(1 if performance["posted_write_enable"] else 0)}),
  .PostedCommandDepth({performance["posted_write_depth"]})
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
                fail_emit(f"master {id_} upsizer input is not 32-bit")
            signal = f"stage_axi_{stage}"
            declarations.append(axi_decl(signal, 64, current_id))
            instances.append(
                f"  ocn_axi_width_upsizer_32_to_64 #(.IdWidth({current_id})) i_stage_{stage}_upsizer (\n    .clk_i({clock_signal(current_clock)}), .rst_ni({reset_signal(current_clock)}), .axi32({source}), .axi64({signal}));"
            )
            source = signal
            current_width = 64
        elif match := ID_ADAPTER.fullmatch(adapter):
            in_id, out_id = map(int, match.groups())
            if current_id != in_id or source is None:
                fail_emit(f"master {id_} ID adapter input mismatch")
            signal = f"stage_axi_{stage}"
            declarations.append(axi_decl(signal, current_width, out_id))
            instances.append(
                id_adapter(stage, source, signal, current_width, current_clock, in_id, out_id)
            )
            source = signal
            current_id = out_id
        elif adapter == "axi_ingress_cdc":
            signal = f"stage_axi_{stage}"
            declarations.append(axi_decl(signal, current_width, current_id))
            instances.append(
                chomp(
                    f"""ocn_axi_ingress_cdc #(
  .IdWidth({current_id}), .DataWidth({current_width}),
  .LogDepth({performance["cdc_log_depth"]}),
  .SyncStages({performance["cdc_sync_stages"]})
) i_stage_{stage}_cdc (
  .src_clk_i(endpoint_clk_i), .src_rst_ni(endpoint_rst_ni), .counter_clear_i(1'b0),
  .src_axi({source}), .fabric_clk_i(fabric_clk_i), .fabric_rst_ni(fabric_rst_ni),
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
                f"  axi_cut_intf #(.BYPASS(1'b0), .ADDR_WIDTH(32), .DATA_WIDTH({current_width}), .ID_WIDTH({current_id}), .USER_WIDTH(1)) i_stage_{stage}_slice (\n    .clk_i({clock_signal(current_clock)}), .rst_ni({reset_signal(current_clock)}), .in({source}), .out({signal}));"
            )
            source = signal
        else:
            fail_emit(f"master {id_} has unsupported emitted adapter {adapter}")
    if not (source and current_width == fabric_width and (current_id == local_id)):
        fail_emit(f"master {id_} chain does not reach normalized AXI")
    if protocol != "ahb_lite":
        instances.append(
            """  assign idle_o = 1'b1;
  assign protocol_error_count_o = '0;
  assign axi_error_count_o = '0;
  assign posted_axi_error_count_o = '0;
  assign posted_axi_error_sticky_o = 1'b0;
  assign posted_write_outstanding_o = '0;"""
        )
    if not cdc_seen:
        instances.append("  assign cdc_command_high_water_o = '0;")
    instances.append(f"  `AXI_ASSIGN(normalized_axi, {source})")
    return MASTER_CHAIN.format(
        config=config_name,
        endpoint=id_,
        ports=",\n".join(ports),
        declarations="\n".join(declarations),
        instances="\n".join(instances),
        adapters="|".join(chain),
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


def emit_target(
    config_name: str,
    endpoint: dict,
    plan: dict,
    fabric: dict,
    regions: list[dict],
    island: dict | None = None,
    peripherals: list[dict] | None = None,
) -> str:
    if peripherals is None:
        peripherals = []
    id_ = plan["id"]
    protocol = endpoint["protocol"]
    endpoint_width = integer(endpoint["data_width"], f"target {id_} width")
    endpoint_id = integer(endpoint.get("id_width", 0), f"target {id_} ID width")
    fabric_width = fabric["data_width"]
    target_id = fabric["target_id_width"]
    chain = plan["target_adapters"]
    performance = endpoint["resolved_performance"]
    if island and (not island["windows"]):
        island = {
            **island,
            **{"windows": [{"start": region["start"], "end": region["end"]} for region in regions]},
        }
    if island is not None:
        endpoint_suffix = f" [{len(island['peripherals']) - 1}:0]"
    else:
        endpoint_suffix = ""
    if protocol == "axi4":
        endpoint_port = "    AXI_BUS.Master endpoint_axi"
    elif protocol == "ahb_lite":
        endpoint_port = "    OCN_AHB_LITE.Master endpoint_ahb"
    elif protocol == "apb3":
        endpoint_port = f"    OCN_APB3.Master endpoint_apb{endpoint_suffix}"
    elif protocol == "apb4":
        endpoint_port = f"    APB.Master endpoint_apb{endpoint_suffix}"
    else:
        endpoint_port = fail_emit(f"target {id_} has unsupported protocol {protocol}")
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
    queue_seen = False
    cdc_seen = False
    if not regions:
        fail_emit(f"target {id_} has no address region")
    range_start = min(region["start"] for region in regions)
    range_end = max(region["end"] for region in regions)
    for stage, adapter in enumerate(item for item in chain if item != "direct"):
        if adapter == "axi_target_cdc":
            signal = f"stage_axi_{stage}"
            declarations.append(axi_decl(signal, current_width, current_id))
            instances.append(
                chomp(
                    f"""ocn_axi_ingress_cdc #(
  .IdWidth({current_id}), .DataWidth({current_width}),
  .LogDepth({performance["cdc_log_depth"]}),
  .SyncStages({performance["cdc_sync_stages"]})
) i_stage_{stage}_cdc (
  .src_clk_i(fabric_clk_i), .src_rst_ni(fabric_rst_ni), .counter_clear_i(1'b0),
  .src_axi({source}), .fabric_clk_i(endpoint_clk_i), .fabric_rst_ni(endpoint_rst_ni),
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
                f"  axi_cut_intf #(.BYPASS(1'b0), .ADDR_WIDTH(32), .DATA_WIDTH({current_width}), .ID_WIDTH({current_id}), .USER_WIDTH(1)) i_stage_{stage}_slice (\n    .clk_i({clock_signal(current_clock)}), .rst_ni({reset_signal(current_clock)}), .in({source}), .out({signal}));"
            )
            source = signal
        elif adapter == "axi_b_response_slice":
            signal = f"stage_axi_{stage}"
            declarations.append(axi_decl(signal, current_width, current_id))
            instances.append(
                f"  axi_cut_intf #(.BYPASS(1'b0), .BYPASS_AW(1'b1), .BYPASS_W(1'b1), .BYPASS_AR(1'b1), .BYPASS_R(1'b1), .ADDR_WIDTH(32), .DATA_WIDTH({current_width}), .ID_WIDTH({current_id}), .USER_WIDTH(1)) i_stage_{stage}_b_slice (\n    .clk_i({clock_signal(current_clock)}), .rst_ni({reset_signal(current_clock)}), .in({source}), .out({signal}));"
            )
            source = signal
        elif adapter == "axi_transaction_fifo":
            signal = f"stage_axi_{stage}"
            declarations.append(axi_decl(signal, current_width, current_id))
            instances.append(
                f"  ocn_axi_transaction_fifo #(.DataWidth({current_width}), .IdWidth({current_id}), .Depth({performance['queue_depth']})) i_stage_{stage}_queue (\n    .clk_i({clock_signal(current_clock)}), .rst_ni({reset_signal(current_clock)}), .axi_in({source}), .axi_out({signal}), .command_high_water_o(queue_high_water_o));"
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
                f"  ocn_axi_burst_limit #(.IdWidth({current_id}), .DataWidth({current_width}), .MaxLen(8'd{max_len}), .CutPath(1'b1), .CutMonitorPath(1'b1)) i_stage_{stage}_limit (\n    .clk_i({clock_signal(current_clock)}), .rst_ni({reset_signal(current_clock)}), .axi_in({source}), .axi_out({signal}));"
            )
            source = signal
        elif adapter == "axi_burst_splitter":
            pass
        elif adapter == "axi_width_downsizer_64_to_32":
            if current_width != 64:
                fail_emit(f"target {id_} downsizer input is not 64-bit")
            signal = f"stage_axi_{stage}"
            declarations.append(axi_decl(signal, 32, current_id))
            if fabric.get("narrow_read_duplicate_lanes", False):
                duplicate_lanes = "1'b1"
            else:
                duplicate_lanes = "1'b0"
            instances.append(
                f"  ocn_axi_width_downsizer_64_to_32 #(.IdWidth({current_id}), .NarrowReadDuplicateLanes({duplicate_lanes})) i_stage_{stage}_down (\n    .clk_i({clock_signal(current_clock)}), .rst_ni({reset_signal(current_clock)}), .axi64({source}), .axi32({signal}));"
            )
            source = signal
            current_width = 32
        elif match := ID_ADAPTER.fullmatch(adapter):
            in_id, out_id = map(int, match.groups())
            if current_id != in_id or source is None:
                fail_emit(f"target {id_} ID adapter input mismatch")
            signal = f"stage_axi_{stage}"
            declarations.append(axi_decl(signal, current_width, out_id))
            instances.append(
                id_adapter(stage, source, signal, current_width, current_clock, in_id, out_id)
            )
            source = signal
            current_id = out_id
        elif adapter == "axi_to_ahb_lite":
            instances.append(
                f"  ocn_axi_to_ahb_lite #(.DataWidth({current_width}), .IdWidth({current_id})) i_stage_{stage}_ahb (\n    .clk_i({clock_signal(current_clock)}), .rst_ni({reset_signal(current_clock)}), .axi({source}), .ahb(endpoint_ahb));"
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
  .IdWidth({current_id}), .EnforceBurstRange(1'b1),
  .TargetStartAddr(32'h{range_start:08x}), .TargetEndAddr(32'h{range_end:08x})
) i_stage_{stage}_lite (
  .clk_i({clock_signal(current_clock)}), .rst_ni({reset_signal(current_clock)}),
  .axi({source}), .axi_lite({signal}));
"""
                )
            )
            source = signal
        elif adapter == "axi_lite_to_apb4_cdc":
            if island is not None:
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
                    f"  typedef axi_pkg::xbar_rule_32_t rule_t;\n  localparam rule_t [0:0] EndpointMap = '{{'{{idx: 0, start_addr: 32'h{range_start:08x}, end_addr: 32'h{range_end:08x}}}}};"
                )
                instances.append(
                    f"""  ocn_axi_lite_apb4_cdc_island #(.CdcLogDepth({performance["cdc_log_depth"]}), .rule_t(rule_t)) i_stage_{stage}_apb4 (
    .fabric_clk_i({clock_signal(current_clock)}), .fabric_rst_ni({reset_signal(current_clock)}), .axi_lite({source}),
    .periph_clk_i(endpoint_clk_i), .periph_rst_ni(endpoint_rst_ni), .apb_target(endpoint_apb), .addr_map_i(EndpointMap));"""
                )
            source = None
        elif adapter == "axi_lite_to_apb3_cdc":
            if island is not None:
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
  localparam rule_t [0:0] EndpointMap = '{{'{{idx: 0, start_addr: 32'h{range_start:08x}, end_addr: 32'h{range_end:08x}}}}};
  OCN_APB3 #(.ADDR_WIDTH(32), .DATA_WIDTH(32)) endpoint_targets [0:0] ();"""
                )
                instances.append(
                    chomp(
                        f"""ocn_axi_lite_apb3_multislave_cdc_island #(
  .NumTargets(1), .NumAddrRules(1), .NumIslandAddrRules(1),
  .CdcLogDepth({performance["cdc_log_depth"]}), .rule_t(rule_t)
) i_stage_{stage}_apb3 (
  .fabric_clk_i({clock_signal(current_clock)}), .fabric_rst_ni({reset_signal(current_clock)}),
  .axi_lite({source}), .periph_clk_i(endpoint_clk_i), .periph_rst_ni(endpoint_rst_ni),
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
            fail_emit(f"target {id_} has unsupported emitted adapter {adapter}")
    if protocol == "axi4":
        if not (source and current_width == endpoint_width and (current_id == endpoint_id)):
            fail_emit(f"target {id_} chain does not reach endpoint AXI")
        instances.append(f"  `AXI_ASSIGN(endpoint_axi, {source})")
    elif source is not None:
        fail_emit(f"target {id_} chain did not terminate at {protocol}")
    if not queue_seen:
        instances.append("  assign queue_high_water_o = '0;")
    if not cdc_seen:
        instances.append("  assign cdc_command_high_water_o = '0;")
    return TARGET_CHAIN.format(
        config=config_name,
        endpoint=id_,
        ports=",\n".join(ports),
        declarations="\n".join(declarations),
        instances="\n".join(instances),
        adapters="|".join(chain),
    )


def island_maps(island: dict, peripherals: list[dict]) -> str:
    windows = island["windows"]
    names = island["peripherals"]
    if not windows:
        fail_emit(f"island {island['name']} has no global window")
    if not names:
        fail_emit(f"island {island['name']} has no peripheral")
    if len(peripherals) != len(names):
        fail_emit(f"island {island['name']} peripheral map is incomplete")

    def rule(index: int, window: dict) -> str:
        return f"'{{idx: {index}, start_addr: 32'h{window['start']:08x}, end_addr: 32'h{window['end']:08x}}}"

    island_rules = [rule(0, window) for window in windows]
    local_rules = [
        rule(index, window)
        for index, device in enumerate(peripherals)
        for window in (device, *device.get("aliases", []))
    ]
    return chomp(
        f"""typedef axi_pkg::xbar_rule_32_t rule_t;
localparam rule_t [{len(windows) - 1}:0] IslandMap = '{{{", ".join(island_rules)}}};
localparam rule_t [{len(local_rules) - 1}:0] LocalMap = '{{{", ".join(local_rules)}}};
"""
    )


def multislave_apb_instance(
    protocol: str,
    stage: int,
    source: str,
    current_clock: str,
    island: dict,
    peripherals: list[dict],
    cdc_log_depth: int,
) -> str:
    count = len(island["peripherals"])
    windows = len(island["windows"])
    rules = sum(1 + len(peripheral.get("aliases", [])) for peripheral in peripherals)
    module_name = f"ocn_axi_lite_{protocol}_multislave_cdc_island"
    return chomp(
        f"""{module_name} #(
  .NumTargets({count}), .NumAddrRules({rules}), .NumIslandAddrRules({windows}),
  .CdcLogDepth({cdc_log_depth}), .rule_t(rule_t)
) i_stage_{stage}_{protocol} (
  .fabric_clk_i({clock_signal(current_clock)}), .fabric_rst_ni({reset_signal(current_clock)}),
  .axi_lite({source}), .periph_clk_i(endpoint_clk_i), .periph_rst_ni(endpoint_rst_ni),
  .counter_clear_i(1'b0), .apb_targets(endpoint_apb),
  .island_addr_map_i(IslandMap), .local_addr_map_i(LocalMap),
  .request_count_o(), .error_count_o(), .local_miss_count_o(), .timeout_count_o());
"""
    )
