from socgen.lib.support import (
    chomp,
    flat_map_values,
    has_value,
    lookup,
    number_text,
    reverse,
    stringify,
    union,
)


class Error(Exception):
    pass


def emit(ir):
    try:
        name = ir["config"]
        template_name = f"{name}_fabric_template.sv"
        smoke_name = f"{name}_fabric_template_smoke.sv"
        return {
            template_name: template(ir),
            smoke_name: smoke(ir),
            "template_name": template_name,
            "smoke_name": smoke_name,
        }
    except KeyError as error:
        raise Error(f"resolved IR missing {stringify(error.args[0])}")


def template(ir):
    name = ir["config"]
    fabric = ir["fabric"]
    masters = ir["masters"]
    targets = ir["targets"]
    regions = ir["regions"]
    address_width = fabric["address_width"]
    data_width = fabric["data_width"]
    local_id_width = fabric["local_id_width"]
    target_id_width = fabric["target_id_width"]
    performance = ir["performance"]["fabric"]
    cdc_log_depth = performance["ingress_cdc_log_depth"]
    cdc_sync_stages = performance["ingress_cdc_sync_stages"]
    max_master_transactions = performance["max_master_transactions"]
    max_target_transactions = performance["max_target_transactions"]
    qos = ir["performance"]["qos"]
    qos_enabled = qos["enabled"]
    qos_runtime = qos["runtime_config"]
    management = ir["features"].get("runtime_config", {"enabled": False})
    boot_master = lookup(management.get("authorized_masters", []), 0)
    boot_mask = management.get("boot_region_mask", 0)
    boot_master_mask = management.get("authorized_master_mask", 0)

    def build_boot_acl_default(master):
        if master["name"] == boot_master:
            value = boot_mask
        else:
            value = 0
        return f"{len(regions)}'h{stringify(number_text(value, 16))}"

    boot_acl_defaults = ", ".join(
        map(stringify, [build_boot_acl_default(master) for master in reverse(masters)])
    )
    reset_fabric_enable = management.get("reset_fabric_enable", False) is True

    def build_source_default(master):
        config = qos["masters"][master["name"]]
        value = union(config["priority"] << 1, 0 if has_value(config["admission_enable"]) else 1)
        return "32'h%08x" % (value,)

    source_defaults = ", ".join(
        map(stringify, [build_source_default(master) for master in reverse(masters)])
    )

    def build_target_default(target):
        config = qos["targets"][target["name"]]
        value = union(1 << 31 if has_value(config["enabled"]) else 0, config["grant_quantum"])
        return "32'h%08x" % (value,)

    target_defaults = ", ".join(
        map(stringify, [build_target_default(target) for target in reverse(targets)])
    )

    def build_aging_default(target):
        config = qos["targets"][target["name"]]
        thresholds = config["aging_thresholds"]
        value = union(
            union(union(config["max_promotions"] << 30, thresholds[2] << 20), thresholds[1] << 10),
            thresholds[0],
        )
        return "32'h%08x" % (value,)

    aging_defaults = ", ".join(
        map(stringify, [build_aging_default(target) for target in reverse(targets)])
    )
    target_index_width = max([(len(targets) - 1).bit_length(), 1])
    rules = ",\n      ".join(
        map(
            stringify,
            [
                f"'{{idx: 32'd{stringify(region['target_index'])}, start_addr: {hex(region['start'])}, end_addr: {hex(region['end'])}}}"
                for region in reverse(regions)
            ],
        )
    )
    starts = ", ".join(map(stringify, [hex(region["start"]) for region in reverse(regions)]))
    ends = ", ".join(map(stringify, [hex(region["end"]) for region in reverse(regions)]))
    target_indices = ", ".join(
        map(
            stringify,
            [
                f"{stringify(target_index_width)}'d{stringify(region['target_index'])}"
                for region in reverse(regions)
            ],
        )
    )
    master_by_name = {entry["name"]: entry["index"] for entry in masters}

    def build_acl(region):
        return [
            f"    acl_mask[{stringify(master_by_name[master])}][{region['index']}] = 1'b1;"
            for master in region["access"]
        ]

    acl = "\n".join(map(stringify, flat_map_values(build_acl(region) for region in regions)))
    return f"""// Generated normalized AXI fabric template. Do not edit.
module socgen_{name}_fabric_template #(
  parameter bit EnableRuntimeConfig = 1'b{stringify(1 if has_value(qos_runtime) else 0)},
  parameter bit InputsAlreadyNormalized = 1'b0
) (
  input logic [{stringify(len(masters) - 1)}:0] master_clk_i,
  input logic [{stringify(len(masters) - 1)}:0] master_rst_ni,
  AXI_BUS.Slave normalized_masters [{stringify(len(masters) - 1)}:0],
  input logic fabric_clk_i, input logic fabric_rst_ni,
  AXI_BUS.Master normalized_targets [{stringify(len(targets) - 1)}:0],
  input logic [ocn_cfg_pkg::OCN_CFG_ADDR_WIDTH-1:0] cfg_awaddr_i,
  input logic cfg_awvalid_i, output logic cfg_awready_o,
  input logic [31:0] cfg_wdata_i, input logic [3:0] cfg_wstrb_i, input logic cfg_wvalid_i,
  output logic cfg_wready_o, output logic [1:0] cfg_bresp_o, output logic cfg_bvalid_o,
  input logic cfg_bready_i,
  input logic [ocn_cfg_pkg::OCN_CFG_ADDR_WIDTH-1:0] cfg_araddr_i,
  input logic cfg_arvalid_i,
  output logic cfg_arready_o, output logic [31:0] cfg_rdata_o,
  output logic [1:0] cfg_rresp_o, output logic cfg_rvalid_o, input logic cfg_rready_i,
  output logic fabric_enable_o, output logic quiesce_o, output logic cfg_apply_pulse_o,
  output logic fabric_idle_o, output logic [{stringify(len(masters) - 1)}:0][31:0] master_cfg_o,
  output logic [{stringify(len(masters) - 1)}:0][31:0] decerr_count_o,
  output logic [{stringify(len(masters) - 1)}:0][31:0] master_accepted_count_o,
  output logic [{stringify(len(masters) - 1)}:0][31:0] master_completed_count_o,
  output logic [{stringify(len(masters) - 1)}:0][31:0] master_outstanding_o,
  output logic [{stringify(len(masters) - 1)}:0][31:0] master_outstanding_hwm_o,
  output logic [{stringify(len(masters) - 1)}:0][31:0] master_command_stall_cycles_o,
  output logic [{stringify(len(masters) - 1)}:0][31:0] master_response_stall_cycles_o,
  output logic [{stringify(len(masters) - 1)}:0] master_overflow_status_o,
  output logic [{stringify(len(masters) - 1)}:0][31:0] master_command_wait_max_o,
  output logic [{stringify(len(masters) - 1)}:0][31:0] master_max_service_gap_o,
  output logic [{stringify(len(masters) - 1)}:0][31:0] master_response_error_count_o,
  output logic [{stringify(len(targets) - 1)}:0][31:0] qos_grant_count_o,
  output logic [{stringify(len(targets) - 1)}:0][31:0] qos_max_service_gap_o,
  output logic [{stringify(len(targets) - 1)}:0][31:0] qos_max_age_o,
  output logic [{stringify(len(masters) - 1)}:0][31:0] qos_promotion_count_o,
  output logic [{stringify(len(masters) - 1)}:0][31:0] qos_budget_blocked_cycles_o
);
  typedef axi_pkg::xbar_rule_32_t rule_t;
  localparam int unsigned NumMasters = {len(masters)};
  localparam int unsigned NumTargets = {len(targets)};
  localparam int unsigned NumRegions = {len(regions)};
  localparam rule_t [NumRegions-1:0] AddrMap = '{{
    {stringify(rules)}
  }};
  localparam logic [NumRegions-1:0][31:0] RegionStart = '{{{stringify(starts)}}};
  localparam logic [NumRegions-1:0][31:0] RegionEnd = '{{{stringify(ends)}}};
  localparam logic [NumRegions-1:0][{stringify(target_index_width - 1)}:0] RegionTarget = '{{{stringify(target_indices)}}};
  localparam logic [NumMasters-1:0][31:0] QosSourceDefaults = '{{{stringify(source_defaults)}}};
  localparam logic [NumTargets-1:0][31:0] QosTargetDefaults = '{{{stringify(target_defaults)}}};
  localparam logic [NumTargets-1:0][31:0] QosAgingDefaults = '{{{stringify(aging_defaults)}}};
  localparam logic [NumMasters-1:0][NumRegions-1:0] BootAclReset = '{{{stringify(boot_acl_defaults)}}};
  localparam logic [NumMasters-1:0] BootMasterMask = {len(masters)}'h{stringify(number_text(boot_master_mask, 16))};
  logic [NumMasters-1:0][NumRegions-1:0] acl_mask;

  always_comb begin
    acl_mask = '0;
{stringify(acl)}
  end

  if (EnableRuntimeConfig) begin : gen_runtime_config
    ocn_cfg_multiclock_xbar #(
      .NumMasters(NumMasters), .NumTargets(NumTargets), .NumAddrRules(NumRegions),
      .NumRegions(NumRegions), .AddrWidth({address_width}), .DataWidth({data_width}),
      .MasterIdWidth({stringify(local_id_width)}), .UserWidth(1), .CdcLogDepth({stringify(cdc_log_depth)}),
      .CdcSyncStages({stringify(cdc_sync_stages)}),
      .BypassIngressCdc(InputsAlreadyNormalized),
      .MaxMasterTransactions({stringify(max_master_transactions)}),
      .MaxTargetTransactions({stringify(max_target_transactions)}),
      .EnableQos(1'b{stringify(1 if has_value(qos_enabled) else 0)}),
      .FabricEnableReset(1'b{stringify(1 if has_value(reset_fabric_enable) else 0)}), .AclReset(BootAclReset),
      .QuiesceAcl(BootAclReset), .RequiredUngatedMasterMask(BootMasterMask),
      .rule_t(rule_t)
    ) i_fabric (
      .master_clk_i, .master_rst_ni, .masters(normalized_masters),
      .fabric_clk_i, .fabric_rst_ni, .targets(normalized_targets),
      .addr_map_i(AddrMap), .region_start_i(RegionStart), .region_end_i(RegionEnd),
      .region_target_i(RegionTarget),
      .cfg_awaddr_i, .cfg_awvalid_i, .cfg_awready_o,
      .cfg_wdata_i, .cfg_wstrb_i, .cfg_wvalid_i, .cfg_wready_o,
      .cfg_bresp_o, .cfg_bvalid_o, .cfg_bready_i,
      .cfg_araddr_i, .cfg_arvalid_i, .cfg_arready_o,
      .cfg_rdata_o, .cfg_rresp_o, .cfg_rvalid_o, .cfg_rready_i,
      .fabric_enable_o, .quiesce_o, .cfg_apply_pulse_o, .fabric_idle_o,
      .master_cfg_o, .decerr_count_o,
      .master_accepted_count_o, .master_completed_count_o, .master_outstanding_o,
      .master_outstanding_hwm_o, .master_command_stall_cycles_o,
      .master_response_stall_cycles_o, .master_overflow_status_o,
      .master_command_wait_max_o, .master_max_service_gap_o,
      .master_response_error_count_o,
      .qos_grant_count_o, .qos_max_service_gap_o, .qos_max_age_o,
      .qos_promotion_count_o, .qos_budget_blocked_cycles_o
    );
  end else begin : gen_static_config
    ocn_multiclock_xbar #(
      .NumMasters(NumMasters), .NumTargets(NumTargets), .NumAddrRules(NumRegions),
      .NumRegions(NumRegions), .AddrWidth({address_width}), .DataWidth({data_width}),
      .MasterIdWidth({stringify(local_id_width)}), .UserWidth(1), .CdcLogDepth({stringify(cdc_log_depth)}),
      .CdcSyncStages({stringify(cdc_sync_stages)}),
      .BypassIngressCdc(InputsAlreadyNormalized),
      .MaxMasterTransactions({stringify(max_master_transactions)}),
      .MaxTargetTransactions({stringify(max_target_transactions)}),
      .EnableQos(1'b{stringify(1 if has_value(qos_enabled) else 0)}), .rule_t(rule_t)
    ) i_fabric (
      .master_clk_i, .master_rst_ni, .masters(normalized_masters),
      .fabric_clk_i, .fabric_rst_ni, .targets(normalized_targets),
      .addr_map_i(AddrMap), .region_start_i(RegionStart), .region_end_i(RegionEnd),
      .region_target_i(RegionTarget), .acl_mask_i(acl_mask),
      .qos_source_cfg_i(QosSourceDefaults), .qos_target_cfg_i(QosTargetDefaults),
      .qos_aging_cfg_i(QosAgingDefaults), .telemetry_clear_i(1'b0),
      .master_accepted_count_o, .master_completed_count_o, .master_outstanding_o,
      .master_outstanding_hwm_o, .master_outstanding_cycles_o(),
      .master_command_stall_cycles_o, .master_response_stall_cycles_o,
      .master_overflow_status_o, .master_command_wait_cycles_o(),
      .master_command_wait_max_o, .master_max_service_gap_o,
      .master_response_error_count_o,
      .master_command_wait_histogram_o(), .target_accepted_count_o(),
      .target_completed_count_o(), .target_outstanding_o(), .target_outstanding_hwm_o(),
      .target_outstanding_cycles_o(), .target_command_stall_cycles_o(),
      .target_response_stall_cycles_o(), .target_overflow_status_o(),
      .qos_grant_count_o, .qos_max_service_gap_o, .qos_max_age_o,
      .qos_promotion_count_o, .qos_budget_blocked_cycles_o
    );
    assign cfg_awready_o = 1'b0;
    assign cfg_wready_o = 1'b0;
    assign cfg_bresp_o = axi_pkg::RESP_DECERR;
    assign cfg_bvalid_o = 1'b0;
    assign cfg_arready_o = 1'b0;
    assign cfg_rdata_o = '0;
    assign cfg_rresp_o = axi_pkg::RESP_DECERR;
    assign cfg_rvalid_o = 1'b0;
    assign fabric_enable_o = 1'b1;
    assign quiesce_o = 1'b0;
    assign cfg_apply_pulse_o = 1'b0;
    assign fabric_idle_o = &master_rst_ni && !(|master_outstanding_o);
    assign master_cfg_o = '0;
    assign decerr_count_o = '0;
  end

  initial begin
    if ({stringify(target_id_width)} != {stringify(local_id_width)} + $clog2(NumMasters))
      $fatal(1, "generated target ID width does not match xbar source expansion");
    $display("SOCGEN_GENERIC_FABRIC_TEMPLATE_PASS masters=%0d targets=%0d regions=%0d data={data_width} id={stringify(local_id_width)}/{stringify(target_id_width)}",
             NumMasters, NumTargets, NumRegions);
  end
endmodule
"""


def smoke(ir):
    name = ir["config"]
    fabric = ir["fabric"]
    masters = ir["masters"]
    targets = ir["targets"]
    regions = ir["regions"]
    runtime = ir["backend"] in ["generic_fabric", "typed_fabric"]
    iterations = ir["verification"].get("runtime_iterations", 1)
    address_width = fabric["address_width"]
    data_width = fabric["data_width"]
    local_id_width = fabric["local_id_width"]
    target_id_width = fabric["target_id_width"]
    qos = ir["performance"]["qos"]
    promotion_sum = " + ".join(
        map(stringify, [f"qos_promotion_count[{master['index']}]" for master in masters])
    )
    if qos["enabled"] and (not has_value(qos["runtime_config"])):
        qos_runtime_check = chomp(
            f"""if (qos_grant_count == '0) $fatal(1, "generated QoS admitted no commands");
if ((qos_max_age == '0) || (qos_promotion_count == '0))
  $fatal(1, "generated QoS aging path was not exercised");
$display("SOCGEN_GENERATED_QOS_RUNTIME_PASS grants=%0d max_age=%0d promotions=%0d",
         qos_grant_count[0], qos_max_age[0], {stringify(promotion_sum)});
"""
        )
    else:
        qos_runtime_check = ""
    if has_value(runtime):
        watchdog = max([2000000, iterations * 1000])

        def build_master_instance(master):
            index = master["index"]
            allowed = next(
                (region for region in regions if master["name"] in region["access"]), None
            )
            denied = next(
                (region for region in regions if master["name"] not in region["access"]), None
            )
            if not has_value(allowed):
                raise Error(f"generic_fabric master {master['name']} has no allowed runtime region")
            allowed_address = allowed["start"] + index * (data_width // 8)
            if not allowed_address + data_width // 8 <= allowed["end"]:
                raise Error(
                    f"generic_fabric master {master['name']} runtime address exceeds region"
                )
            if has_value(denied):
                denied_address = denied["start"]
            else:
                denied_address = 0
            return chomp(
                f"""ocn_tb_axi_smoke_master #(
  .AddrWidth({address_width}), .DataWidth({data_width}), .IdWidth({stringify(local_id_width)}),
  .AllowedAddr({hex(allowed_address)}), .DeniedAddr({hex(denied_address)}),
  .TestDenied(1'b{stringify(1 if has_value(denied) else 0)}),
  .Iterations({stringify(iterations)}),
  .DataValue({data_width}'h{stringify(f"%0{stringify(data_width // 4)}x" % (1359740928 + index,))})
) i_master_{index} (
  .clk_i(master_clk[{index}]), .rst_ni(master_rst_n[{index}]),
  .axi(normalized_masters[{index}]), .done_o(master_done[{index}]),
  .error_o(master_error[{index}])
);
"""
            )

        master_instances = "\n".join(
            map(stringify, [build_master_instance(master) for master in masters])
        )
        target_instances = "\n".join(
            map(
                stringify,
                [
                    chomp(
                        f"""ocn_tb_axi_smoke_memory i_target_{target["index"]} (
  .clk_i(fabric_clk), .rst_ni(fabric_rst_n), .axi(normalized_targets[{target["index"]}])
);
"""
                    )
                    for target in targets
                ],
            )
        )
        declarations = f"""logic [{stringify(len(masters) - 1)}:0] master_done;
logic [{stringify(len(masters) - 1)}:0] master_error;
assign master_clk = {{{len(masters)}{{fabric_clk}}}};
always #5 fabric_clk = ~fabric_clk;
{stringify(master_instances)}
{stringify(target_instances)}
"""
        initial = f"""initial begin
  master_rst_n = '0;
  fabric_rst_n = 1'b0;
  repeat (8) @(posedge fabric_clk);
  fabric_rst_n = 1'b1;
  master_rst_n = '1;
end
initial begin
  wait (&master_done);
  repeat (8) @(posedge fabric_clk);
  if (|master_error) $fatal(1, "generic fabric runtime scoreboard failed");
  {stringify(qos_runtime_check)}
  $display("SOCGEN_GENERIC_FABRIC_TEMPLATE_ELAB_PASS masters={len(masters)} targets={len(targets)} regions={len(regions)}");
  $display("SOCGEN_GENERIC_FABRIC_TEMPLATE_RUNTIME_PASS masters={len(masters)} targets={len(targets)} regions={len(regions)} acl_recovery=pass");
  $finish;
end
initial begin
  #{stringify(watchdog)};
  $fatal(1, "generic fabric runtime watchdog expired");
end
"""
    else:
        declarations = ""
        initial = f"""initial begin
  $display("SOCGEN_GENERIC_FABRIC_TEMPLATE_ELAB_PASS masters={len(masters)} targets={len(targets)} regions={len(regions)}");
  $finish;
end
"""
    return f"""// Generated simulation-only elaboration boundary. Do not edit.
module socgen_{name}_fabric_template_smoke;
  logic [{stringify(len(masters) - 1)}:0] master_clk;
  logic [{stringify(len(masters) - 1)}:0] master_rst_n;
  logic fabric_clk = 1'b0;
  logic fabric_rst_n;
  logic cfg_awready, cfg_wready, cfg_bvalid, cfg_arready, cfg_rvalid;
  logic [1:0] cfg_bresp, cfg_rresp;
  logic [31:0] cfg_rdata;
  logic fabric_enable, quiesce, cfg_apply, fabric_idle;
  logic [{stringify(len(masters) - 1)}:0][31:0] master_cfg, decerr_count;
  logic [{stringify(len(targets) - 1)}:0][31:0] qos_grant_count, qos_max_service_gap, qos_max_age;
  logic [{stringify(len(masters) - 1)}:0][31:0] qos_promotion_count, qos_budget_blocked_cycles;
  AXI_BUS #(
    .AXI_ADDR_WIDTH({address_width}), .AXI_DATA_WIDTH({data_width}),
    .AXI_ID_WIDTH({stringify(local_id_width)}), .AXI_USER_WIDTH(1)
  ) normalized_masters [{stringify(len(masters) - 1)}:0] ();
  AXI_BUS #(
    .AXI_ADDR_WIDTH({address_width}), .AXI_DATA_WIDTH({data_width}),
    .AXI_ID_WIDTH({stringify(target_id_width)}), .AXI_USER_WIDTH(1)
  ) normalized_targets [{stringify(len(targets) - 1)}:0] ();
  {stringify(declarations)}

  socgen_{name}_fabric_template i_template (
    .master_clk_i(master_clk), .master_rst_ni(master_rst_n),
    .normalized_masters, .fabric_clk_i(fabric_clk), .fabric_rst_ni(fabric_rst_n),
    .normalized_targets,
    .cfg_awaddr_i('0), .cfg_awvalid_i(1'b0), .cfg_awready_o(cfg_awready),
    .cfg_wdata_i('0), .cfg_wstrb_i('0), .cfg_wvalid_i(1'b0), .cfg_wready_o(cfg_wready),
    .cfg_bresp_o(cfg_bresp), .cfg_bvalid_o(cfg_bvalid), .cfg_bready_i(1'b0),
    .cfg_araddr_i('0), .cfg_arvalid_i(1'b0), .cfg_arready_o(cfg_arready),
    .cfg_rdata_o(cfg_rdata), .cfg_rresp_o(cfg_rresp), .cfg_rvalid_o(cfg_rvalid),
    .cfg_rready_i(1'b0), .fabric_enable_o(fabric_enable), .quiesce_o(quiesce),
    .cfg_apply_pulse_o(cfg_apply), .fabric_idle_o(fabric_idle),
    .master_cfg_o(master_cfg), .decerr_count_o(decerr_count),
    .qos_grant_count_o(qos_grant_count), .qos_max_service_gap_o(qos_max_service_gap),
    .qos_max_age_o(qos_max_age), .qos_promotion_count_o(qos_promotion_count),
    .qos_budget_blocked_cycles_o(qos_budget_blocked_cycles)
  );

  {stringify(initial)}
endmodule
"""


def hex(value):
    return "32'h%08x" % (value,)
