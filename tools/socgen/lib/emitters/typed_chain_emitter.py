"""Assemble the fabric top, endpoint wrappers and runtime testbench."""

from socgen.lib.emitters.typed_chain_common import Error as Error
from socgen.lib.emitters.typed_chain_common import fail_emit
from socgen.lib.emitters.typed_chain_endpoints import emit_master, emit_target
from socgen.lib.emitters.typed_chain_smoke import emit_smoke
from socgen.lib.support import (
    chomp,
    has_value,
    lookup,
    stringify,
)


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


FABRIC_TOP = """// Generated typed endpoint composition. Do not edit.
module socgen_{config}_typed_fabric_top #(
  parameter bit EnableRuntimeConfig = 1'b{management_enabled}
) (
{ports}
);
{declarations}
{instances}
endmodule
"""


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
    return FABRIC_TOP.format(
        config=stringify(config_name),
        management_enabled=stringify(1 if has_value(management_enabled) else 0),
        ports=",\n".join(map(stringify, ports)),
        declarations="\n".join(map(stringify, declarations)),
        instances="\n".join(map(stringify, instances)),
    )
