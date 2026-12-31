import re

from socgen.lib.support import (
    chomp,
    flat_map_values,
    has_value,
    index_of,
    lookup,
    match_pattern,
    parse_int,
    stringify,
)


class Error(Exception):
    pass


def emit_resolved(resolved_ir):
    fabric_ir = resolved_ir["fabric"]
    fabric = {
        "data_width": fabric_ir["data_width"],
        "local_id_width": fabric_ir["local_id_width"],
        "target_id_width": fabric_ir["target_id_width"],
        "clock_domain": fabric_ir["clock_domain"],
        "narrow_read_duplicate_lanes": fabric_ir.get("narrow_read_duplicate_lanes", False),
    }
    masters = {
        entry["name"]: {**entry["endpoint"], **{"resolved_performance": entry["performance"]}}
        for entry in resolved_ir["masters"]
    }
    targets = {
        entry["name"]: {**entry["endpoint"], **{"resolved_performance": entry["performance"]}}
        for entry in resolved_ir["targets"]
    }
    regions = [
        {
            "name": region["name"],
            "target": region["target"],
            "start": region["start"],
            "end": region["end"],
            "access": region["access"],
        }
        for region in resolved_ir["regions"]
    ]
    islands = resolved_ir.get("islands", [])
    peripherals = resolved_ir.get("peripherals", [])
    return emit(
        config_name=resolved_ir["config"],
        masters=masters,
        targets=targets,
        master_plans=[entry["plan"] for entry in resolved_ir["masters"]],
        target_plans=[entry["plan"] for entry in resolved_ir["targets"]],
        fabric=fabric,
        regions=regions,
        islands=islands,
        peripherals=peripherals,
        management=resolved_ir["features"].get("runtime_config", {"enabled": False}),
        runtime=resolved_ir["backend"] == "typed_fabric"
        and resolved_ir["verification"].get("typed_runtime", True),
        runtime_iterations=resolved_ir["verification"].get("runtime_iterations", 1),
        runtime_profile=resolved_ir["verification"],
    )


def emit(
    *,
    config_name,
    masters,
    targets,
    master_plans,
    target_plans,
    fabric,
    regions,
    islands=None,
    peripherals=None,
    management={"enabled": False},
    runtime=False,
    runtime_iterations=1,
    runtime_profile=None,
):
    if runtime_profile is None:
        runtime_profile = {}
    if peripherals is None:
        peripherals = []
    if islands is None:
        islands = []
    files = {}
    island_by_target = {island["target"]: island for island in islands}
    for plan in master_plans:
        endpoint = masters[plan["id"]]
        name = f"{config_name}_master_{stringify(plan['id'])}_chain.sv"
        files[name] = emit_master(config_name, endpoint, plan, fabric)
    for plan in target_plans:
        endpoint = targets[plan["id"]]
        endpoint_regions = [region for region in regions if region["target"] == plan["id"]]
        island = lookup(island_by_target, plan["id"])
        if has_value(island):

            def render_island_peripheral(name):
                return next(
                    (
                        entry
                        for entry in peripherals
                        if entry["island"] == island["name"] and entry["name"] == name
                    ),
                    None,
                ) or fail_emit(f"island {island['name']} references unknown peripheral {name}")

            island_peripherals = [render_island_peripheral(name) for name in island["peripherals"]]
        else:
            island_peripherals = []
        name = f"{config_name}_target_{stringify(plan['id'])}_chain.sv"
        files[name] = emit_target(
            config_name, endpoint, plan, fabric, endpoint_regions, island, island_peripherals
        )
    top_name = f"{config_name}_typed_fabric_top.sv"
    files[top_name] = emit_top(
        config_name,
        masters,
        targets,
        master_plans,
        target_plans,
        fabric,
        island_by_target,
        management,
    )
    smoke_name = f"{config_name}_typed_chain_smoke.sv"
    files[smoke_name] = emit_smoke(
        config_name,
        masters,
        targets,
        master_plans,
        target_plans,
        fabric,
        regions,
        island_by_target,
        management,
        runtime,
        runtime_iterations,
        runtime_profile,
    )
    return {"files": files, "smoke_name": smoke_name}


def emit_top(
    config_name, masters, targets, master_plans, target_plans, fabric, island_by_target, management
):
    ports = [
        "    input logic fabric_clk_i",
        "    input logic fabric_rst_ni",
        "    input logic [ocn_cfg_pkg::OCN_CFG_ADDR_WIDTH-1:0] cfg_awaddr_i",
        "    input logic cfg_awvalid_i",
        "    output logic cfg_awready_o",
        "    input logic [31:0] cfg_wdata_i",
        "    input logic [3:0] cfg_wstrb_i",
        "    input logic cfg_wvalid_i",
        "    output logic cfg_wready_o",
        "    output logic [1:0] cfg_bresp_o",
        "    output logic cfg_bvalid_o",
        "    input logic cfg_bready_i",
        "    input logic [ocn_cfg_pkg::OCN_CFG_ADDR_WIDTH-1:0] cfg_araddr_i",
        "    input logic cfg_arvalid_i",
        "    output logic cfg_arready_o",
        "    output logic [31:0] cfg_rdata_o",
        "    output logic [1:0] cfg_rresp_o",
        "    output logic cfg_rvalid_o",
        "    input logic cfg_rready_i",
        "    output logic fabric_enable_o",
        "    output logic quiesce_o",
        "    output logic cfg_apply_pulse_o",
        "    output logic fabric_idle_o",
        f"    output logic [{stringify(len(master_plans) - 1)}:0][31:0] master_cfg_o",
        f"    output logic [{stringify(len(master_plans) - 1)}:0][31:0] decerr_count_o",
        f"    output logic [{stringify(len(master_plans) - 1)}:0][31:0] master_accepted_count_o",
        f"    output logic [{stringify(len(master_plans) - 1)}:0][31:0] master_completed_count_o",
        f"    output logic [{stringify(len(master_plans) - 1)}:0][31:0] master_outstanding_o",
        f"    output logic [{stringify(len(master_plans) - 1)}:0][31:0] master_outstanding_hwm_o",
        f"    output logic [{stringify(len(master_plans) - 1)}:0][31:0] master_command_stall_cycles_o",
        f"    output logic [{stringify(len(master_plans) - 1)}:0][31:0] master_response_stall_cycles_o",
        f"    output logic [{stringify(len(master_plans) - 1)}:0] master_overflow_status_o",
        f"    output logic [{stringify(len(master_plans) - 1)}:0][31:0] master_command_wait_max_o",
        f"    output logic [{stringify(len(master_plans) - 1)}:0][31:0] master_max_service_gap_o",
        f"    output logic [{stringify(len(master_plans) - 1)}:0][31:0] master_response_error_count_o",
        f"    output logic [{stringify(len(master_plans) - 1)}:0][31:0] master_cdc_high_water_o",
        f"    output logic [{stringify(len(target_plans) - 1)}:0][31:0] target_cdc_high_water_o",
        f"    output logic [{stringify(len(target_plans) - 1)}:0][31:0] target_queue_high_water_o",
    ]
    for plan in master_plans:
        id_ = plan["id"]
        protocol = stringify(masters[id_]["protocol"])
        ports.append(f"    input logic master_{stringify(id_)}_clk_i")
        ports.append(f"    input logic master_{stringify(id_)}_rst_ni")
        ports.append(
            f"    OCN_AHB_LITE.Slave master_{stringify(id_)}"
            if protocol == "ahb_lite"
            else f"    AXI_BUS.Slave master_{stringify(id_)}"
        )
    for plan in target_plans:
        id_ = plan["id"]
        protocol = stringify(targets[id_]["protocol"])
        modport = {
            "axi4": "AXI_BUS.Master",
            "ahb_lite": "OCN_AHB_LITE.Master",
            "apb3": "OCN_APB3.Master",
            "apb4": "APB.Master",
        }[protocol]
        island = lookup(island_by_target, id_)
        if has_value(island):
            endpoint_suffix = f" [{stringify(len(island['peripherals']) - 1)}:0]"
        else:
            endpoint_suffix = ""
        ports.append(f"    input logic target_{stringify(id_)}_clk_i")
        ports.append(f"    input logic target_{stringify(id_)}_rst_ni")
        ports.append(
            f"    {stringify(modport)} target_{stringify(id_)}{stringify(endpoint_suffix)}"
        )
    declarations = [
        f"  logic [{stringify(len(master_plans) - 1)}:0] normalized_master_clk;",
        f"  logic [{stringify(len(master_plans) - 1)}:0] normalized_master_rst_n;",
        f"  AXI_BUS #(.AXI_ADDR_WIDTH(32), .AXI_DATA_WIDTH({fabric['data_width']}), .AXI_ID_WIDTH({stringify(fabric['local_id_width'])}), .AXI_USER_WIDTH(1)) normalized_masters [{stringify(len(master_plans) - 1)}:0] ();",
        f"  AXI_BUS #(.AXI_ADDR_WIDTH(32), .AXI_DATA_WIDTH({fabric['data_width']}), .AXI_ID_WIDTH({stringify(fabric['target_id_width'])}), .AXI_USER_WIDTH(1)) normalized_targets [{stringify(len(target_plans) - 1)}:0] ();",
    ]
    instances = []
    management_enabled = management.get("enabled", False) is True
    if has_value(management_enabled):
        management_master = management["authorized_masters"][0]
    else:
        management_master = None
    if has_value(management_enabled):
        if not any(plan["id"] == management_master for plan in master_plans):
            fail_emit(
                f"management master {stringify(management_master)} is not in the typed master plan"
            )
        endpoint = masters[management_master]
        if endpoint["protocol"] != "axi4":
            fail_emit(f"management master {stringify(management_master)} must be AXI4")
        declarations.extend(
            [
                f"  AXI_BUS #(.AXI_ADDR_WIDTH(32), .AXI_DATA_WIDTH({endpoint['data_width']}), .AXI_ID_WIDTH({endpoint['id_width']}), .AXI_USER_WIDTH(1)) management_data_axi ();",
                "  logic [ocn_cfg_pkg::OCN_CFG_ADDR_WIDTH-1:0] management_cfg_awaddr, management_cfg_araddr;",
                "  logic management_cfg_awvalid, management_cfg_awready, management_cfg_wvalid, management_cfg_wready;",
                "  logic management_cfg_bvalid, management_cfg_bready, management_cfg_arvalid, management_cfg_arready;",
                "  logic management_cfg_rvalid, management_cfg_rready;",
                "  logic [31:0] management_cfg_wdata, management_cfg_rdata;",
                "  logic [3:0] management_cfg_wstrb;",
                "  logic [1:0] management_cfg_bresp, management_cfg_rresp;",
            ]
        )
    for index, plan in enumerate(master_plans):
        id_ = plan["id"]
        protocol = stringify(masters[id_]["protocol"])
        if protocol == "ahb_lite":
            endpoint_port = "endpoint_ahb"
        else:
            endpoint_port = "endpoint_axi"
        if id_ == management_master:
            endpoint_signal = "management_data_axi"
        else:
            endpoint_signal = f"master_{stringify(id_)}"
        if id_ == management_master:
            management_end = management["base_address"] + management["size_bytes"]
            instances.append(
                chomp(
                    f"""ocn_axi_management_split #(
  .DataWidth({masters[id_]["data_width"]}),
  .IdWidth({masters[id_]["id_width"]}),
  .NarrowReadDuplicateLanes(1'b{stringify(1 if has_value(fabric.get("narrow_read_duplicate_lanes", False)) else 0)}),
  .ManagementBase(32'h{stringify("%08x" % (management["base_address"],))}),
  .ManagementEnd(32'h{stringify("%08x" % (management_end,))})
) i_management_split (
  .source_clk_i(master_{stringify(id_)}_clk_i), .source_rst_ni(master_{stringify(id_)}_rst_ni),
  .cfg_clk_i(fabric_clk_i), .cfg_rst_ni(fabric_rst_ni),
  .axi_in(master_{stringify(id_)}), .data_axi(management_data_axi),
  .cfg_awaddr_o(management_cfg_awaddr), .cfg_awvalid_o(management_cfg_awvalid),
  .cfg_awready_i(management_cfg_awready), .cfg_wdata_o(management_cfg_wdata),
  .cfg_wstrb_o(management_cfg_wstrb), .cfg_wvalid_o(management_cfg_wvalid),
  .cfg_wready_i(management_cfg_wready), .cfg_bresp_i(management_cfg_bresp),
  .cfg_bvalid_i(management_cfg_bvalid), .cfg_bready_o(management_cfg_bready),
  .cfg_araddr_o(management_cfg_araddr), .cfg_arvalid_o(management_cfg_arvalid),
  .cfg_arready_i(management_cfg_arready), .cfg_rdata_i(management_cfg_rdata),
  .cfg_rresp_i(management_cfg_rresp), .cfg_rvalid_i(management_cfg_rvalid),
  .cfg_rready_o(management_cfg_rready));
assign cfg_awready_o = 1'b0;
assign cfg_wready_o = 1'b0;
assign cfg_bresp_o = axi_pkg::RESP_DECERR;
assign cfg_bvalid_o = 1'b0;
assign cfg_arready_o = 1'b0;
assign cfg_rdata_o = '0;
assign cfg_rresp_o = axi_pkg::RESP_DECERR;
assign cfg_rvalid_o = 1'b0;
"""
                )
            )
        instances.append(
            chomp(
                f"""assign normalized_master_clk[{index}] = fabric_clk_i;
assign normalized_master_rst_n[{index}] = fabric_rst_ni;
socgen_{config_name}_master_{stringify(id_)}_chain i_master_{stringify(id_)} (
  .endpoint_clk_i(master_{stringify(id_)}_clk_i), .endpoint_rst_ni(master_{stringify(id_)}_rst_ni),
  .fabric_clk_i(fabric_clk_i), .fabric_rst_ni(fabric_rst_ni),
  .{stringify(endpoint_port)}({stringify(endpoint_signal)}), .normalized_axi(normalized_masters[{index}]),
  .idle_o(), .protocol_error_count_o(), .axi_error_count_o(),
  .posted_axi_error_count_o(), .posted_axi_error_sticky_o(), .posted_write_outstanding_o(),
  .cdc_command_high_water_o(master_cdc_high_water_o[{index}]));
"""
            )
        )
    for index, plan in enumerate(target_plans):
        id_ = plan["id"]
        protocol = stringify(targets[id_]["protocol"])
        if protocol == "axi4":
            endpoint_port = "endpoint_axi"
        elif protocol == "ahb_lite":
            endpoint_port = "endpoint_ahb"
        else:
            endpoint_port = "endpoint_apb"
        instances.append(
            chomp(
                f"""socgen_{config_name}_target_{stringify(id_)}_chain i_target_{stringify(id_)} (
  .fabric_clk_i(fabric_clk_i), .fabric_rst_ni(fabric_rst_ni),
  .endpoint_clk_i(target_{stringify(id_)}_clk_i), .endpoint_rst_ni(target_{stringify(id_)}_rst_ni),
  .normalized_axi(normalized_targets[{index}]), .{stringify(endpoint_port)}(target_{stringify(id_)}),
  .cdc_command_high_water_o(target_cdc_high_water_o[{index}]),
  .queue_high_water_o(target_queue_high_water_o[{index}]));
"""
            )
        )
    if has_value(management_enabled):
        cfg_connections = chomp(
            """.cfg_awaddr_i(management_cfg_awaddr), .cfg_awvalid_i(management_cfg_awvalid), .cfg_awready_o(management_cfg_awready),
.cfg_wdata_i(management_cfg_wdata), .cfg_wstrb_i(management_cfg_wstrb), .cfg_wvalid_i(management_cfg_wvalid), .cfg_wready_o(management_cfg_wready),
.cfg_bresp_o(management_cfg_bresp), .cfg_bvalid_o(management_cfg_bvalid), .cfg_bready_i(management_cfg_bready),
.cfg_araddr_i(management_cfg_araddr), .cfg_arvalid_i(management_cfg_arvalid), .cfg_arready_o(management_cfg_arready),
.cfg_rdata_o(management_cfg_rdata), .cfg_rresp_o(management_cfg_rresp), .cfg_rvalid_o(management_cfg_rvalid), .cfg_rready_i(management_cfg_rready),
"""
        )
    else:
        cfg_connections = chomp(
            """.cfg_awaddr_i, .cfg_awvalid_i, .cfg_awready_o,
.cfg_wdata_i, .cfg_wstrb_i, .cfg_wvalid_i, .cfg_wready_o,
.cfg_bresp_o, .cfg_bvalid_o, .cfg_bready_i,
.cfg_araddr_i, .cfg_arvalid_i, .cfg_arready_o,
.cfg_rdata_o, .cfg_rresp_o, .cfg_rvalid_o, .cfg_rready_i,
"""
        )
    instances.append(
        chomp(
            f"""socgen_{config_name}_fabric_template #(
  .EnableRuntimeConfig(EnableRuntimeConfig),
  .InputsAlreadyNormalized(1'b1)
) i_fabric (
  .master_clk_i(normalized_master_clk), .master_rst_ni(normalized_master_rst_n),
  .normalized_masters, .fabric_clk_i, .fabric_rst_ni, .normalized_targets,
  {stringify(cfg_connections)}
  .fabric_enable_o, .quiesce_o, .cfg_apply_pulse_o, .fabric_idle_o,
  .master_cfg_o, .decerr_count_o,
  .master_accepted_count_o, .master_completed_count_o, .master_outstanding_o,
  .master_outstanding_hwm_o, .master_command_stall_cycles_o,
  .master_response_stall_cycles_o, .master_overflow_status_o,
  .master_command_wait_max_o, .master_max_service_gap_o,
  .master_response_error_count_o,
  .qos_grant_count_o(), .qos_max_service_gap_o(), .qos_max_age_o(),
  .qos_promotion_count_o(), .qos_budget_blocked_cycles_o());
"""
        )
    )
    return """// Generated typed endpoint composition. Do not edit.
module socgen_{}_typed_fabric_top #(
  parameter bit EnableRuntimeConfig = 1'b{}
) (
{}
);
{}
{}
endmodule
""".format(
        stringify(config_name),
        stringify(1 if has_value(management_enabled) else 0),
        stringify(",\n".join(map(stringify, ports))),
        stringify("\n".join(map(stringify, declarations))),
        stringify("\n".join(map(stringify, instances))),
    )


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
    return """// Generated capability-driven ingress chain. Do not edit.
module socgen_{}_master_{}_chain(
{}
);
{}
{}
  initial $display("SOCGEN_TYPED_MASTER_CHAIN_PASS endpoint={} adapters={}");
endmodule
""".format(
        stringify(config_name),
        stringify(id_),
        stringify(",\n".join(map(stringify, ports))),
        stringify("\n".join(map(stringify, declarations))),
        stringify("\n".join(map(stringify, instances))),
        stringify(id_),
        stringify("|".join(map(stringify, chain))),
    )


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
    return """// Generated capability-driven target chain. Do not edit.
module socgen_{}_target_{}_chain(
{}
);
{}
{}
  initial $display("SOCGEN_TYPED_TARGET_CHAIN_PASS endpoint={} adapters={}");
endmodule
""".format(
        stringify(config_name),
        stringify(id_),
        stringify(",\n".join(map(stringify, ports))),
        stringify("\n".join(map(stringify, declarations))),
        stringify("\n".join(map(stringify, instances))),
        stringify(id_),
        stringify("|".join(map(stringify, chain))),
    )


def emit_smoke(
    config_name,
    masters,
    targets,
    master_plans,
    target_plans,
    fabric,
    regions,
    island_by_target,
    management,
    runtime,
    runtime_iterations,
    runtime_profile,
):
    declarations = []
    runtime_mode = stringify(runtime_profile.get("runtime_mode", "sequential"))
    runtime_window = integer(
        runtime_profile.get("runtime_window", 1), "verification.runtime_window"
    )
    runtime_burst_length = integer(
        runtime_profile.get("runtime_burst_length", 1), "verification.runtime_burst_length"
    )
    runtime_target_stall = integer(
        runtime_profile.get("runtime_target_stall_cycles", 0),
        "verification.runtime_target_stall_cycles",
    )
    runtime_response_backpressure = integer(
        runtime_profile.get("runtime_response_backpressure_period", 0),
        "verification.runtime_response_backpressure_period",
    )
    runtime_aw_w_gap = integer(
        runtime_profile.get("runtime_aw_w_gap_cycles", 0), "verification.runtime_aw_w_gap_cycles"
    )
    runtime_response_backpressure_cycles = integer(
        runtime_profile.get("runtime_response_backpressure_cycles", 0),
        "verification.runtime_response_backpressure_cycles",
    )
    outstanding_runtime = runtime_mode in ["outstanding_read", "outstanding_write"]
    protocol_runtime = runtime_mode == "write_protocol"
    performance_runtime = outstanding_runtime or protocol_runtime
    performance_target_cdc = performance_runtime and any(
        "axi_target_cdc" in plan["target_adapters"] for plan in target_plans
    )
    if has_value(management.get("enabled", False)):
        management_master_names = management["authorized_masters"]
    else:
        management_master_names = []

    def render_management_async_master_name(plan):
        endpoint = masters[plan["id"]]
        if endpoint["name"] not in management_master_names:
            return None
        if "axi_ingress_cdc" not in plan["ingress_adapters"]:
            return None
        return endpoint["name"]

    management_async_master_names = [
        entry
        for entry in (render_management_async_master_name(plan) for plan in master_plans)
        if entry is not None and entry is not False
    ]
    management_runtime = management.get("enabled", False) is True
    if has_value(management_runtime):
        fabric_reset = "fabric_rst_n"
    else:
        fabric_reset = "rst_n"
    top_ports = [
        ".fabric_clk_i(clk)",
        f".fabric_rst_ni({stringify(fabric_reset)})",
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
        ".fabric_idle_o()",
        ".master_cfg_o()",
        ".decerr_count_o()",
        ".master_cdc_high_water_o(master_cdc_high_water)",
        ".target_cdc_high_water_o(target_cdc_high_water)",
        ".target_queue_high_water_o(target_queue_high_water)",
    ]
    declarations.append(
        f"  logic [{stringify(len(master_plans) - 1)}:0][31:0] master_cdc_high_water;"
    )
    declarations.append(
        f"  logic [{stringify(len(target_plans) - 1)}:0][31:0] target_cdc_high_water;"
    )
    declarations.append(
        f"  logic [{stringify(len(target_plans) - 1)}:0][31:0] target_queue_high_water;"
    )
    for plan in master_plans:
        id_ = plan["id"]
        endpoint = masters[id_]
        protocol = stringify(endpoint["protocol"])
        declarations.append(
            f"  OCN_AHB_LITE #(.ADDR_WIDTH(32), .DATA_WIDTH(32)) master_{stringify(id_)}_endpoint ();"
            if protocol == "ahb_lite"
            else axi_decl(
                f"master_{stringify(id_)}_endpoint", endpoint["data_width"], endpoint["id_width"]
            )
        )
        if endpoint["name"] in management_async_master_names:
            endpoint_clock = "management_clk"
        elif has_value(performance_runtime):
            endpoint_clock = "runtime_source_clk"
        else:
            endpoint_clock = "clk"
        if endpoint["name"] in management_async_master_names:
            endpoint_reset = "management_rst_n"
        else:
            endpoint_reset = fabric_reset
        top_ports.extend(
            [
                f".master_{stringify(id_)}_clk_i({stringify(endpoint_clock)})",
                f".master_{stringify(id_)}_rst_ni({stringify(endpoint_reset)})",
                f".master_{stringify(id_)}(master_{stringify(id_)}_endpoint)",
            ]
        )
    for plan in target_plans:
        id_ = plan["id"]
        endpoint = targets[id_]
        protocol = stringify(endpoint["protocol"])
        island = lookup(island_by_target, id_)
        if has_value(island):
            endpoint_suffix = f" [{stringify(len(island['peripherals']) - 1)}:0]"
        else:
            endpoint_suffix = ""
        if protocol == "axi4":
            declarations.append(
                axi_decl(
                    f"target_{stringify(id_)}_endpoint",
                    endpoint["data_width"],
                    endpoint.get("id_width", 0),
                )
            )
        elif protocol == "ahb_lite":
            declarations.append(
                f"  OCN_AHB_LITE #(.ADDR_WIDTH(32), .DATA_WIDTH(32)) target_{stringify(id_)}_endpoint ();"
            )
        elif protocol == "apb3":
            declarations.append(
                f"  OCN_APB3 #(.ADDR_WIDTH(32), .DATA_WIDTH(32)) target_{stringify(id_)}_endpoint{stringify(endpoint_suffix)} ();"
            )
        elif protocol == "apb4":
            declarations.append(
                f"  APB #(.ADDR_WIDTH(32), .DATA_WIDTH(32)) target_{stringify(id_)}_endpoint{stringify(endpoint_suffix)} ();"
            )
        if performance_runtime and "axi_target_cdc" in plan["target_adapters"]:
            endpoint_clock = "runtime_target_clk"
        else:
            endpoint_clock = "clk"
        top_ports.extend(
            [
                f".target_{stringify(id_)}_clk_i({stringify(endpoint_clock)})",
                f".target_{stringify(id_)}_rst_ni({stringify(fabric_reset)})",
                f".target_{stringify(id_)}(target_{stringify(id_)}_endpoint)",
            ]
        )
    runtime_declarations = ""
    runtime_instances = ""
    runtime_watchdog_ns = max(
        [
            2000000,
            runtime_iterations
            * runtime_burst_length
            * (runtime_target_stall + runtime_window + 100)
            * 10,
        ]
    )
    runtime_completion = f"""repeat (4) @(posedge clk);
$display("SOCGEN_TYPED_CHAIN_SMOKE_PASS masters={len(master_plans)} targets={len(target_plans)}");
$finish;
"""
    if has_value(runtime):

        def render_runtime_master(plan):
            endpoint = masters[plan["id"]]
            management_authorized = (
                not has_value(management.get("enabled", False))
                or endpoint["name"] in management["authorized_masters"]
            )
            return (
                management_authorized
                and stringify(endpoint["protocol"]) == "axi4"
                and (
                    integer(endpoint["data_width"], "runtime master width") == fabric["data_width"]
                )
                and (integer(endpoint["id_width"], "runtime master ID") == fabric["local_id_width"])
            )

        runtime_master = next((plan for plan in master_plans if render_runtime_master(plan)), None)
        if not has_value(runtime_master):
            fail_emit("typed runtime requires one native fabric-width AXI master")
        master_id = runtime_master["id"]
        master_index = index_of(master_plans, runtime_master)
        management_async_runtime = masters[master_id]["name"] in management_async_master_names
        if has_value(management_async_runtime):
            runtime_clock = "management_clk"
        elif has_value(performance_runtime):
            runtime_clock = "runtime_source_clk"
        else:
            runtime_clock = "clk"
        if has_value(management_async_runtime):
            runtime_reset = "management_rst_n"
        else:
            runtime_reset = fabric_reset
        selected_region = runtime_profile.get("runtime_region")
        if has_value(selected_region):
            runtime_region = next(
                (region for region in regions if region["name"] == selected_region), None
            )
        else:

            def render_runtime_region(region):
                endpoint = targets[region["target"]]
                return master_id in region["access"] and stringify(endpoint["protocol"]) == "axi4"

            runtime_region = next(
                (region for region in regions if render_runtime_region(region)), None
            )
        if selected_region and (not has_value(runtime_region)):
            fail_emit(f"typed runtime region {stringify(selected_region)} is absent")
        if not has_value(runtime_region):
            fail_emit(f"typed runtime master {stringify(master_id)} lacks a target region")
        if master_id not in runtime_region["access"]:
            fail_emit(
                f"typed runtime master {stringify(master_id)} cannot access region {runtime_region['name']}"
            )
        boot_invariant = management.get("enabled", False) and bool(management["boot_regions"])
        if has_value(boot_invariant):
            boot_name = lookup(management["boot_regions"], 0)
            boot_region_index = (
                _found
                if (
                    _found := next(
                        (
                            pos
                            for (pos, region) in enumerate(regions)
                            if region["name"] == boot_name
                        ),
                        None,
                    )
                )
                is not None
                else fail_emit(
                    f"management boot region {stringify(boot_name)} is absent from the typed region plan"
                )
            )
        else:
            boot_region_index = 0
        target_id = runtime_region["target"]
        target_index = next(
            (pos for (pos, plan) in enumerate(target_plans) if plan["id"] == target_id), None
        )
        runtime_target_plan = target_plans[target_index]
        runtime_target_protocol = stringify(targets[target_id]["protocol"])
        if performance_runtime and runtime_target_protocol != "axi4":
            fail_emit(f"{stringify(runtime_mode)} runtime requires an AXI target region")
        if performance_runtime and "axi_target_cdc" in runtime_target_plan["target_adapters"]:
            runtime_target_clock = "runtime_target_clk"
        else:
            runtime_target_clock = "clk"
        address = runtime_region["start"]
        runtime_data = 0x7479706564000001 & ((1 << fabric["data_width"]) - 1)
        endpoint_width = integer(targets[target_id]["data_width"], "runtime target data width")
        if runtime_target_protocol != "axi4" and endpoint_width < fabric["data_width"]:
            # A narrow register returns the same pattern in each fabric lane.
            lane = runtime_data & ((1 << endpoint_width) - 1)
            runtime_data = 0
            for offset in range(0, fabric["data_width"], endpoint_width):
                runtime_data |= lane << offset
        if has_value(management.get("enabled", False)):

            def render_unauthorized_ahb(plan):
                endpoint = masters[plan["id"]]
                return (
                    stringify(endpoint["protocol"]) == "ahb_lite"
                    and endpoint["name"] not in management["authorized_masters"]
                )

            unauthorized_ahb = next(
                (plan for plan in master_plans if render_unauthorized_ahb(plan)), None
            )
        else:
            unauthorized_ahb = None
        runtime_declarations = "  logic runtime_done, runtime_error;"
        if has_value(performance_runtime):
            runtime_declarations = (
                runtime_declarations
                + """
logic [7:0] runtime_target_last_aw_len, runtime_target_last_ar_len;
logic [31:0] runtime_target_write_bursts, runtime_target_read_bursts;
logic [31:0] runtime_target_write_beats, runtime_target_read_beats;
"""
            )
        if has_value(outstanding_runtime):
            if has_value(management.get("enabled", False)):
                fail_emit(
                    f"{stringify(runtime_mode)} runtime is incompatible with management bootstrap"
                )
            master_performance = masters[master_id]["resolved_performance"]
            if runtime_mode == "outstanding_write":
                capacity_key = "max_write_outstanding"
            else:
                capacity_key = "max_read_outstanding"
            if runtime_mode == "outstanding_write":
                capacity_name = "write"
            else:
                capacity_name = "read"
            if runtime_window > master_performance[capacity_key]:
                fail_emit(
                    f"runtime window {stringify(runtime_window)} exceeds master {stringify(master_id)} {stringify(capacity_name)} capacity"
                )
            if runtime_window > 1 << integer(
                masters[master_id]["id_width"], "runtime master ID width"
            ):
                fail_emit(
                    f"runtime window {stringify(runtime_window)} exceeds master {stringify(master_id)} ID capacity"
                )
            master_capabilities = runtime_master["capabilities"]
            target_capabilities = runtime_target_plan["capabilities"]
            if runtime_burst_length > integer(
                master_capabilities["max_burst_length"],
                f"master {stringify(master_id)} max burst length",
            ):
                fail_emit(
                    f"runtime burst length {stringify(runtime_burst_length)} exceeds master {stringify(master_id)} capability"
                )
            if runtime_burst_length > integer(
                target_capabilities["max_burst_length"],
                f"target {stringify(target_id)} max burst length",
            ):
                fail_emit(
                    f"runtime burst length {stringify(runtime_burst_length)} exceeds target {stringify(target_id)} capability"
                )
            if runtime_burst_length > 1 and (
                "incr" not in master_capabilities["burst_types"]
                or "incr" not in target_capabilities["burst_types"]
            ):
                fail_emit(
                    f"runtime multi-beat INCR burst is unsupported on {stringify(master_id)}->{stringify(target_id)}"
                )
            runtime_declarations = (
                runtime_declarations
                + """
logic [63:0] runtime_average_latency;
logic [31:0] runtime_p99_latency, runtime_max_latency, runtime_max_outstanding;
"""
            )
            if runtime_mode == "outstanding_write":
                runtime_declarations = (
                    runtime_declarations + "  logic [31:0] runtime_max_aw_ahead;\n"
                )
                runtime_master_module = "ocn_tb_axi_write_outstanding_master"
            else:
                runtime_master_module = "ocn_tb_axi_read_outstanding_master"
            runtime_master_watchdog = min(
                [
                    max(
                        [
                            10000000,
                            runtime_iterations
                            * runtime_burst_length
                            * (runtime_target_stall + 64)
                            * 10,
                        ]
                    ),
                    4294967295,
                ]
            )
            runtime_master_parameters = chomp(
                f""".AddrWidth(32), .DataWidth({fabric["data_width"]}), .IdWidth({stringify(fabric["local_id_width"])}),
.BaseAddress(32'h{stringify("%08x" % (address,))}), .Iterations({stringify(runtime_iterations)}),
.Window({stringify(runtime_window)}), .BurstLength({stringify(runtime_burst_length)}),
.ResponseBackpressurePeriod({stringify(runtime_response_backpressure)}),
{stringify(f".AwWGapCycles({stringify(runtime_aw_w_gap)})," if runtime_mode == "outstanding_write" else "")}
{stringify(f".ResponseBackpressureCycles({stringify(runtime_response_backpressure_cycles)})," if runtime_mode == "outstanding_write" else "")}
.WatchdogCycles({stringify(runtime_master_watchdog)})
"""
            )
        elif has_value(protocol_runtime):
            runtime_master_module = "ocn_tb_axi_write_protocol_master"
            runtime_master_parameters = chomp(
                f""".AddrWidth(32), .DataWidth({fabric["data_width"]}), .IdWidth({stringify(fabric["local_id_width"])}),
.GoodAddress(32'h{stringify("%08x" % (address,))}),
.ErrorAddress(32'h{stringify("%08x" % (address + 256,))}), .DeniedAddress(32'hf0000000)
"""
            )
        else:
            if has_value(management.get("enabled", False)):
                runtime_master_module = "ocn_tb_axi_runtime_config_master"
            else:
                runtime_master_module = "ocn_tb_axi_smoke_master"
            if has_value(management.get("enabled", False)):
                runtime_master_parameters = chomp(
                    f""".AddrWidth(32), .DataWidth({fabric["data_width"]}), .IdWidth({stringify(fabric["local_id_width"])}),
.NumRegions({len(regions)}), .MasterIndex({stringify(master_index)}),
.TestBootInvariant(1'b{stringify(1 if has_value(boot_invariant) else 0)}), .BootRegionIndex({stringify(boot_region_index)}),
.ExternalBoundaryAfterEnable(1'b{stringify(0 if has_value(boot_invariant) else 1)}),
.ManagementBase(32'h{stringify("%08x" % (management["base_address"],))}),
.ManagementSize({stringify(management["size_bytes"])}),
.DataAddress(32'h{stringify("%08x" % (address,))}), .Iterations({stringify(runtime_iterations)}),
.DataValue({fabric["data_width"]}'h{stringify(f"%0{stringify(fabric['data_width'] // 4)}x" % (runtime_data,))})
"""
                )
            else:
                runtime_master_parameters = chomp(
                    f""".AddrWidth(32), .DataWidth({fabric["data_width"]}), .IdWidth({stringify(fabric["local_id_width"])}),
.AllowedAddr(32'h{stringify("%08x" % (address,))}), .DeniedAddr('0), .TestDenied(1'b0),
.Iterations({stringify(runtime_iterations)}),
.DataValue({fabric["data_width"]}'h{stringify(f"%0{stringify(fabric['data_width'] // 4)}x" % (runtime_data,))})
"""
                )
        if has_value(outstanding_runtime):
            runtime_metric_ports = chomp(
                f""".average_latency_cycles_o(runtime_average_latency),
.p99_latency_cycles_o(runtime_p99_latency),
.max_latency_cycles_o(runtime_max_latency),
.max_outstanding_o(runtime_max_outstanding),
{stringify(".max_aw_ahead_o(runtime_max_aw_ahead)," if runtime_mode == "outstanding_write" else "")}
"""
            )
        else:
            runtime_metric_ports = ""
        if has_value(protocol_runtime):
            runtime_target_error_ports = chomp(
                f""".error_enable_i(1'b1),
.error_address_i(32'h{stringify("%08x" % (address + 256,))}),
.error_address_mask_i(32'hffff_ffff),
"""
            )
        else:
            runtime_target_error_ports = ".error_enable_i(1'b0),\n      .error_address_i('0),\n      .error_address_mask_i('0),"
        if has_value(performance_runtime):
            runtime_target_instance = chomp(
                f"""ocn_tb_axi_burst_memory #(
  .MemWords(65536), .StallCycles({stringify(runtime_target_stall)}), .ErrorAddressMask('0)
) i_runtime_target (
  .clk_i({stringify(runtime_target_clock)}), .rst_ni({stringify(fabric_reset)}), .axi(target_{stringify(target_id)}_endpoint),
  .last_aw_len_o(runtime_target_last_aw_len),
  .last_ar_len_o(runtime_target_last_ar_len),
  .last_aw_cache_o(), .last_aw_prot_o(),
  .last_ar_cache_o(), .last_ar_prot_o(),
  .write_burst_count_o(runtime_target_write_bursts),
  .write_beat_count_o(runtime_target_write_beats),
  .read_burst_count_o(runtime_target_read_bursts),
  .read_beat_count_o(runtime_target_read_beats), {stringify(runtime_target_error_ports)}
  .stall_override_enable_i(1'b0),
  .stall_cycles_i('0), .wait_enable_i(1'b0), .wait_address_i('0),
  .wait_address_mask_i('0), .wait_cycles_i('0), .b_delay_enable_i(1'b0),
  .b_delay_cycles_i('0), .force_b_id_enable_i(1'b0), .force_b_id_i('0),
  .force_r_last_enable_i(1'b0), .force_r_last_value_i(1'b0),
  .force_r_id_enable_i(1'b0), .force_r_id_i('0), .random_wait_enable_i(1'b0),
  .random_wait_seed_i(32'h1), .random_wait_mode_i('0), .rlast_fault_mode_i('0));
"""
            )
        elif runtime_target_protocol == "axi4":
            runtime_target_instance = chomp(
                f"""ocn_tb_axi_smoke_memory i_runtime_target (
  .clk_i({stringify(runtime_target_clock)}), .rst_ni({stringify(fabric_reset)}), .axi(target_{stringify(target_id)}_endpoint));
"""
            )
        elif runtime_target_protocol in ["apb3", "apb4"]:
            island = island_by_target.get(target_id)
            if runtime_target_protocol == "apb3":
                responder = "ocn_platform_apb3_reg_target"
            else:
                responder = "ocn_platform_apb4_reg_target"
            if island is None:
                runtime_target_instance = chomp(
                    f"""{responder} #(.ReadyDelay(1)) i_runtime_target (
  .clk_i({runtime_target_clock}), .rst_ni({fabric_reset}),
  .apb(target_{target_id}_endpoint));
"""
                )
            else:
                runtime_target_instance = chomp(
                    f"""for (genvar runtime_apb_index = 0;
     runtime_apb_index < {len(island["peripherals"])};
     runtime_apb_index++) begin : gen_runtime_apb_target
  {stringify(responder)} #(.ReadyDelay(1)) i_runtime_target (
    .clk_i({stringify(runtime_target_clock)}), .rst_ni({stringify(fabric_reset)}),
    .apb(target_{stringify(target_id)}_endpoint[runtime_apb_index]));
end
"""
                )
        elif runtime_target_protocol == "ahb_lite":
            runtime_target_instance = chomp(
                f"""ocn_platform_ahb_lite_reg_target i_runtime_target (
  .clk_i({stringify(runtime_target_clock)}), .rst_ni({stringify(fabric_reset)}),
  .ahb(target_{stringify(target_id)}_endpoint));
"""
            )
        else:
            runtime_target_instance = fail_emit(
                f"typed sequential runtime target protocol {stringify(runtime_target_protocol)} is unsupported"
            )
        runtime_instances = f"""{stringify(runtime_master_module)} #(
  {stringify(runtime_master_parameters)}
) i_runtime_master (
  .clk_i({stringify(runtime_clock)}), .rst_ni({stringify(runtime_reset)}), .axi(master_{stringify(master_id)}_endpoint),
  {stringify(runtime_metric_ports)}
  {stringify(".target_write_burst_count_i(runtime_target_write_bursts)," if has_value(protocol_runtime) else "")}
  .done_o(runtime_done), .error_o(runtime_error));
{stringify(runtime_target_instance)}
"""
        if has_value(unauthorized_ahb):
            unauthorized_id = unauthorized_ahb["id"]
            runtime_declarations = (
                runtime_declarations + "\n  logic unauthorized_done, unauthorized_error;"
            )
            runtime_instances = (
                runtime_instances
                + f"""ocn_tb_ahb_lite_smoke_master #(
  .DeniedAddr(32'h{stringify("%08x" % (management["base_address"],))}),
  .OnlyDenied(1'b1), .Iterations(1)
) i_unauthorized_management_master (
  .clk_i(clk), .rst_ni({stringify(fabric_reset)}), .ahb(master_{stringify(unauthorized_id)}_endpoint),
  .done_o(unauthorized_done), .error_o(unauthorized_error));
"""
            )
        if has_value(unauthorized_ahb):
            runtime_wait = "wait (runtime_done && unauthorized_done);"
        else:
            runtime_wait = "wait (runtime_done);"
        if has_value(unauthorized_ahb):
            unauthorized_check = 'if (unauthorized_error) $fatal(1, "unauthorized management access did not return AHB ERROR");'
        else:
            unauthorized_check = ""
        if runtime_mode == "outstanding_read":
            performance_marker = chomp(
                f"""$display("SOCGEN_TYPED_CHAIN_PERFORMANCE_METRICS target={stringify(target_id)} transactions={stringify(runtime_iterations)} window={stringify(runtime_window)} queue_depth={stringify(targets[target_id]["resolved_performance"]["queue_depth"])} slices={stringify(targets[target_id]["resolved_performance"]["register_slices"])} ingress_cdc_log_depth={stringify(masters[master_id]["resolved_performance"]["cdc_log_depth"])} target_cdc_log_depth={stringify(targets[target_id]["resolved_performance"]["cdc_log_depth"])} target_stall={stringify(runtime_target_stall)} avg_cycles=%0d p99_cycles=%0d max_cycles=%0d max_outstanding=%0d ingress_cdc_hwm=%0d target_cdc_hwm=%0d queue_hwm=%0d burst_length={stringify(runtime_burst_length)} target_bursts=%0d target_beats=%0d last_len=%0d",
         runtime_average_latency, runtime_p99_latency, runtime_max_latency,
         runtime_max_outstanding, master_cdc_high_water[{stringify(master_index)}],
         target_cdc_high_water[{stringify(target_index)}], target_queue_high_water[{stringify(target_index)}],
         runtime_target_read_bursts, runtime_target_read_beats,
         runtime_target_last_ar_len);
"""
            )
        elif runtime_mode == "outstanding_write":
            performance_marker = chomp(
                f"""$display("SOCGEN_TYPED_CHAIN_WRITE_PERFORMANCE_METRICS target={stringify(target_id)} transactions={stringify(runtime_iterations)} window={stringify(runtime_window)} aw_w_gap={stringify(runtime_aw_w_gap)} b_backpressure={stringify(runtime_response_backpressure_cycles)} queue_depth={stringify(targets[target_id]["resolved_performance"]["queue_depth"])} slices={stringify(targets[target_id]["resolved_performance"]["register_slices"])} ingress_cdc_log_depth={stringify(masters[master_id]["resolved_performance"]["cdc_log_depth"])} target_stall={stringify(runtime_target_stall)} avg_cycles=%0d p99_cycles=%0d max_cycles=%0d max_outstanding=%0d max_aw_ahead=%0d ingress_cdc_hwm=%0d target_cdc_hwm=%0d queue_hwm=%0d burst_length={stringify(runtime_burst_length)} target_bursts=%0d target_beats=%0d last_len=%0d",
         runtime_average_latency, runtime_p99_latency, runtime_max_latency,
         runtime_max_outstanding, runtime_max_aw_ahead,
         master_cdc_high_water[{stringify(master_index)}],
         target_cdc_high_water[{stringify(target_index)}], target_queue_high_water[{stringify(target_index)}],
         runtime_target_write_bursts, runtime_target_write_beats,
         runtime_target_last_aw_len);
"""
            )
        elif has_value(protocol_runtime):
            performance_marker = f'$display("SOCGEN_TYPED_CHAIN_WRITE_PROTOCOL_PASS target={stringify(target_id)} sanitizer=1 target_writes=%0d target_beats=%0d", runtime_target_write_bursts, runtime_target_write_beats);'
        else:
            performance_marker = ""
        runtime_completion = f"""{stringify(runtime_wait)}
repeat (8) @(posedge clk);
if (runtime_error) $fatal(1, "typed generated composition runtime scoreboard failed");
{stringify(unauthorized_check)}
{stringify(performance_marker)}
{stringify('$display("SOCGEN_MANAGEMENT_CDC_POR_PASS fabric_half=%0d management_half=%0d phase=%0d por_mode=%0d skew=%0d", fabric_half_period_ns, management_half_period_ns, management_phase_ns, por_mode, por_skew_cycles);' if has_value(management_async_runtime) else "")}
$display("SOCGEN_TYPED_CHAIN_RUNTIME_PASS master={stringify(master_id)} target={stringify(target_id)} address=0x{stringify("%08x" % (address,))}");
$display("SOCGEN_TYPED_CHAIN_SMOKE_PASS masters={len(master_plans)} targets={len(target_plans)}");
$finish;
"""
    if has_value(management_runtime):
        clock_reset_declarations = chomp(
            """logic clk = 1\'b0;
logic management_clk = 1\'b0;
logic fabric_rst_n = 1\'b0;
logic management_rst_n = 1\'b0;
integer fabric_half_period_ns = 5;
integer management_half_period_ns = 7;
integer management_phase_ns = 0;
integer por_mode = 0;
integer por_skew_cycles = 4;
initial begin
  void\'($value$plusargs("FABRIC_HALF_PERIOD_NS=%d", fabric_half_period_ns));
  if (fabric_half_period_ns < 1) $fatal(1, "FABRIC_HALF_PERIOD_NS must be positive");
  forever #(fabric_half_period_ns) clk = ~clk;
end
initial begin
  void\'($value$plusargs("MANAGEMENT_HALF_PERIOD_NS=%d", management_half_period_ns));
  void\'($value$plusargs("MANAGEMENT_PHASE_NS=%d", management_phase_ns));
  if (management_half_period_ns < 1 || management_phase_ns < 0)
    $fatal(1, "management clock period/phase is invalid");
  #(management_phase_ns);
  forever #(management_half_period_ns) management_clk = ~management_clk;
end
"""
        )
    else:
        clock_reset_declarations = chomp(
            "logic clk = 1'b0;\nlogic rst_n = 1'b0;\nalways #5 clk = ~clk;\n"
        )
    if has_value(management_runtime):
        reset_sequence = chomp(
            """void'($value$plusargs(\"POR_MODE=%d\", por_mode));
void'($value$plusargs(\"POR_SKEW_CYCLES=%d\", por_skew_cycles));
if (por_mode < 0 || por_mode > 2 || por_skew_cycles < 0)
  $fatal(1, \"POR_MODE/POR_SKEW_CYCLES is invalid\");
repeat (4) @(posedge clk);
case (por_mode)
  0: begin
    fabric_rst_n = 1'b1;
    management_rst_n = 1'b1;
  end
  1: begin
    fabric_rst_n = 1'b1;
    repeat (por_skew_cycles) @(posedge clk);
    management_rst_n = 1'b1;
  end
  2: begin
    management_rst_n = 1'b1;
    repeat (por_skew_cycles) @(posedge management_clk);
    fabric_rst_n = 1'b1;
  end
endcase
"""
        )
    else:
        reset_sequence = chomp("repeat (4) @(posedge clk);\nrst_n = 1'b1;\n")
    return """// Generated typed-chain elaboration smoke. Do not edit.
module socgen_{}_typed_chain_smoke;
{}
{}
{}
{}
{}
  socgen_{}_typed_fabric_top i_typed_fabric (
    {}
  );
{}
  initial begin
{}
    {}
  end
  initial begin
    #(64\'d{});
    $fatal(1, "typed generated composition runtime watchdog expired");
  end
endmodule
""".format(
        stringify(config_name),
        stringify(
            "".join(
                map(stringify, [f"  {line}" for line in clock_reset_declarations.splitlines(True)])
            )
        ),
        stringify(
            "  logic runtime_source_clk = 1'b0;\n  always #1 runtime_source_clk = ~runtime_source_clk;"
            if has_value(performance_runtime)
            else ""
        ),
        stringify(
            "  logic runtime_target_clk = 1'b0;\n  always #7 runtime_target_clk = ~runtime_target_clk;"
            if has_value(performance_target_cdc)
            else ""
        ),
        stringify("\n".join(map(stringify, declarations))),
        stringify(runtime_declarations),
        stringify(config_name),
        stringify(",\n      ".join(map(stringify, top_ports))),
        stringify(runtime_instances),
        stringify(
            "".join(map(stringify, [f"    {line}" for line in reset_sequence.splitlines(True)]))
        ),
        stringify(runtime_completion),
        stringify(runtime_watchdog_ns),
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


def axi_decl(name, width, id_width):
    return f"  AXI_BUS #(.AXI_ADDR_WIDTH(32), .AXI_DATA_WIDTH({width}), .AXI_ID_WIDTH({stringify(id_width)}), .AXI_USER_WIDTH(1)) {name} ();"


def clock_signal(domain):
    if domain == "fabric":
        return "fabric_clk_i"
    return "endpoint_clk_i"


def reset_signal(domain):
    if domain == "fabric":
        return "fabric_rst_ni"
    return "endpoint_rst_ni"


def integer(value, label):
    try:
        return parse_int(value)
    except (ValueError, TypeError):
        return fail_emit(f"{label} must be an integer")


def fail_emit(message):
    raise Error(message)
