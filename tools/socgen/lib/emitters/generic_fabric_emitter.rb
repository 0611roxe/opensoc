# frozen_string_literal: true

# Emits the normalized AXI fabric and its elaboration/runtime smoke from a
# Resolved IR document. Endpoint protocol chains are owned by the typed emitter.
module SocgenGenericFabricEmitter
  class Error < StandardError; end

  module_function

  def emit(ir)
    name = ir.fetch('config')
    template_name = "#{name}_fabric_template.sv"
    smoke_name = "#{name}_fabric_template_smoke.sv"
    {
      template_name => template(ir),
      smoke_name => smoke(ir),
      :template_name => template_name,
      :smoke_name => smoke_name
    }
  rescue KeyError => error
    raise Error, "resolved IR missing #{error.key}"
  end

  def template(ir)
    name = ir.fetch('config')
    fabric = ir.fetch('fabric')
    masters = ir.fetch('masters')
    targets = ir.fetch('targets')
    regions = ir.fetch('regions')
    address_width = fabric.fetch('address_width')
    data_width = fabric.fetch('data_width')
    local_id_width = fabric.fetch('local_id_width')
    target_id_width = fabric.fetch('target_id_width')
    performance = ir.fetch('performance').fetch('fabric')
    cdc_log_depth = performance.fetch('ingress_cdc_log_depth')
    cdc_sync_stages = performance.fetch('ingress_cdc_sync_stages')
    max_master_transactions = performance.fetch('max_master_transactions')
    max_target_transactions = performance.fetch('max_target_transactions')
    qos = ir.fetch('performance').fetch('qos')
    qos_enabled = qos.fetch('enabled')
    qos_runtime = qos.fetch('runtime_config')
    management = ir.fetch('features').fetch('runtime_config', { 'enabled' => false })
    boot_master = management.fetch('authorized_masters', []).first
    boot_mask = management.fetch('boot_region_mask', 0)
    boot_master_mask = management.fetch('authorized_master_mask', 0)
    boot_acl_defaults = masters.reverse.map do |master|
      value = master.fetch('name') == boot_master ? boot_mask : 0
      "#{regions.length}'h#{value.to_s(16)}"
    end.join(', ')
    reset_fabric_enable = management.fetch('reset_fabric_enable', false) == true
    source_defaults = masters.reverse.map do |master|
      config = qos.fetch('masters').fetch(master.fetch('name'))
      value = (config.fetch('priority') << 1) | (config.fetch('admission_enable') ? 0 : 1)
      format("32'h%08x", value)
    end.join(', ')
    target_defaults = targets.reverse.map do |target|
      config = qos.fetch('targets').fetch(target.fetch('name'))
      value = (config.fetch('enabled') ? (1 << 31) : 0) | config.fetch('grant_quantum')
      format("32'h%08x", value)
    end.join(', ')
    aging_defaults = targets.reverse.map do |target|
      config = qos.fetch('targets').fetch(target.fetch('name'))
      thresholds = config.fetch('aging_thresholds')
      value = (config.fetch('max_promotions') << 30) |
              (thresholds.fetch(2) << 20) | (thresholds.fetch(1) << 10) | thresholds.fetch(0)
      format("32'h%08x", value)
    end.join(', ')
    target_index_width = [(targets.length - 1).bit_length, 1].max
    rules = regions.reverse.map do |region|
      "'{idx: 32'd#{region.fetch('target_index')}, start_addr: #{hex(region.fetch('start'))}, end_addr: #{hex(region.fetch('end'))}}"
    end.join(",\n      ")
    starts = regions.reverse.map { |region| hex(region.fetch('start')) }.join(', ')
    ends = regions.reverse.map { |region| hex(region.fetch('end')) }.join(', ')
    target_indices = regions.reverse.map do |region|
      "#{target_index_width}'d#{region.fetch('target_index')}"
    end.join(', ')
    master_by_name = masters.to_h { |entry| [entry.fetch('name'), entry.fetch('index')] }
    acl = regions.flat_map do |region|
      region.fetch('access').map do |master|
        "    acl_mask[#{master_by_name.fetch(master)}][#{region.fetch('index')}] = 1'b1;"
      end
    end.join("\n")

    <<~SV
      // Generated normalized AXI fabric template. Do not edit.
      module socgen_#{name}_fabric_template #(
        parameter bit EnableRuntimeConfig = 1'b#{qos_runtime ? 1 : 0},
        parameter bit InputsAlreadyNormalized = 1'b0
      ) (
        input logic [#{masters.length - 1}:0] master_clk_i,
        input logic [#{masters.length - 1}:0] master_rst_ni,
        AXI_BUS.Slave normalized_masters [#{masters.length - 1}:0],
        input logic fabric_clk_i, input logic fabric_rst_ni,
        AXI_BUS.Master normalized_targets [#{targets.length - 1}:0],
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
        output logic fabric_idle_o, output logic [#{masters.length - 1}:0][31:0] master_cfg_o,
        output logic [#{masters.length - 1}:0][31:0] decerr_count_o,
        output logic [#{masters.length - 1}:0][31:0] master_accepted_count_o,
        output logic [#{masters.length - 1}:0][31:0] master_completed_count_o,
        output logic [#{masters.length - 1}:0][31:0] master_outstanding_o,
        output logic [#{masters.length - 1}:0][31:0] master_outstanding_hwm_o,
        output logic [#{masters.length - 1}:0][31:0] master_command_stall_cycles_o,
        output logic [#{masters.length - 1}:0][31:0] master_response_stall_cycles_o,
        output logic [#{masters.length - 1}:0] master_overflow_status_o,
        output logic [#{masters.length - 1}:0][31:0] master_command_wait_max_o,
        output logic [#{masters.length - 1}:0][31:0] master_max_service_gap_o,
        output logic [#{masters.length - 1}:0][31:0] master_response_error_count_o,
        output logic [#{targets.length - 1}:0][31:0] qos_grant_count_o,
        output logic [#{targets.length - 1}:0][31:0] qos_max_service_gap_o,
        output logic [#{targets.length - 1}:0][31:0] qos_max_age_o,
        output logic [#{masters.length - 1}:0][31:0] qos_promotion_count_o,
        output logic [#{masters.length - 1}:0][31:0] qos_budget_blocked_cycles_o
      );
        typedef axi_pkg::xbar_rule_32_t rule_t;
        localparam int unsigned NumMasters = #{masters.length};
        localparam int unsigned NumTargets = #{targets.length};
        localparam int unsigned NumRegions = #{regions.length};
        localparam rule_t [NumRegions-1:0] AddrMap = '{
          #{rules}
        };
        localparam logic [NumRegions-1:0][31:0] RegionStart = '{#{starts}};
        localparam logic [NumRegions-1:0][31:0] RegionEnd = '{#{ends}};
        localparam logic [NumRegions-1:0][#{target_index_width - 1}:0] RegionTarget = '{#{target_indices}};
        localparam logic [NumMasters-1:0][31:0] QosSourceDefaults = '{#{source_defaults}};
        localparam logic [NumTargets-1:0][31:0] QosTargetDefaults = '{#{target_defaults}};
        localparam logic [NumTargets-1:0][31:0] QosAgingDefaults = '{#{aging_defaults}};
        localparam logic [NumMasters-1:0][NumRegions-1:0] BootAclReset = '{#{boot_acl_defaults}};
        localparam logic [NumMasters-1:0] BootMasterMask = #{masters.length}'h#{boot_master_mask.to_s(16)};
        logic [NumMasters-1:0][NumRegions-1:0] acl_mask;

        always_comb begin
          acl_mask = '0;
      #{acl}
        end

        if (EnableRuntimeConfig) begin : gen_runtime_config
          ocn_cfg_multiclock_xbar #(
            .NumMasters(NumMasters), .NumTargets(NumTargets), .NumAddrRules(NumRegions),
            .NumRegions(NumRegions), .AddrWidth(#{address_width}), .DataWidth(#{data_width}),
            .MasterIdWidth(#{local_id_width}), .UserWidth(1), .CdcLogDepth(#{cdc_log_depth}),
            .CdcSyncStages(#{cdc_sync_stages}),
            .BypassIngressCdc(InputsAlreadyNormalized),
            .MaxMasterTransactions(#{max_master_transactions}),
            .MaxTargetTransactions(#{max_target_transactions}),
            .EnableQos(1'b#{qos_enabled ? 1 : 0}),
            .FabricEnableReset(1'b#{reset_fabric_enable ? 1 : 0}), .AclReset(BootAclReset),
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
            .NumRegions(NumRegions), .AddrWidth(#{address_width}), .DataWidth(#{data_width}),
            .MasterIdWidth(#{local_id_width}), .UserWidth(1), .CdcLogDepth(#{cdc_log_depth}),
            .CdcSyncStages(#{cdc_sync_stages}),
            .BypassIngressCdc(InputsAlreadyNormalized),
            .MaxMasterTransactions(#{max_master_transactions}),
            .MaxTargetTransactions(#{max_target_transactions}),
            .EnableQos(1'b#{qos_enabled ? 1 : 0}), .rule_t(rule_t)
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
          if (#{target_id_width} != #{local_id_width} + $clog2(NumMasters))
            $fatal(1, "generated target ID width does not match xbar source expansion");
          $display("SOCGEN_GENERIC_FABRIC_TEMPLATE_PASS masters=%0d targets=%0d regions=%0d data=#{data_width} id=#{local_id_width}/#{target_id_width}",
                   NumMasters, NumTargets, NumRegions);
        end
      endmodule
    SV
  end

  def smoke(ir)
    name = ir.fetch('config')
    fabric = ir.fetch('fabric')
    masters = ir.fetch('masters')
    targets = ir.fetch('targets')
    regions = ir.fetch('regions')
    runtime = %w[generic_fabric typed_fabric].include?(ir.fetch('backend'))
    iterations = ir.fetch('verification').fetch('runtime_iterations', 1)
    address_width = fabric.fetch('address_width')
    data_width = fabric.fetch('data_width')
    local_id_width = fabric.fetch('local_id_width')
    target_id_width = fabric.fetch('target_id_width')
    qos = ir.fetch('performance').fetch('qos')
    promotion_sum = masters.map { |master| "qos_promotion_count[#{master.fetch('index')}]" }.join(' + ')
    qos_runtime_check = if qos.fetch('enabled') && !qos.fetch('runtime_config')
                          <<~SV.chomp
                            if (qos_grant_count == '0) $fatal(1, "generated QoS admitted no commands");
                            if ((qos_max_age == '0) || (qos_promotion_count == '0))
                              $fatal(1, "generated QoS aging path was not exercised");
                            $display("SOCGEN_GENERATED_QOS_RUNTIME_PASS grants=%0d max_age=%0d promotions=%0d",
                                     qos_grant_count[0], qos_max_age[0], #{promotion_sum});
                          SV
                        else
                          ''
                        end
    if runtime
      watchdog = [2_000_000, iterations * 1000].max
      master_instances = masters.map do |master|
        index = master.fetch('index')
        allowed = regions.find { |region| region.fetch('access').include?(master.fetch('name')) }
        denied = regions.find { |region| !region.fetch('access').include?(master.fetch('name')) }
        raise Error, "generic_fabric master #{master.fetch('name')} has no allowed runtime region" unless allowed
        allowed_address = allowed.fetch('start') + index * (data_width / 8)
        raise Error, "generic_fabric master #{master.fetch('name')} runtime address exceeds region" unless
          allowed_address + (data_width / 8) <= allowed.fetch('end')
        denied_address = denied ? denied.fetch('start') : 0
        <<~SV.chomp
          ocn_tb_axi_smoke_master #(
            .AddrWidth(#{address_width}), .DataWidth(#{data_width}), .IdWidth(#{local_id_width}),
            .AllowedAddr(#{hex(allowed_address)}), .DeniedAddr(#{hex(denied_address)}),
            .TestDenied(1'b#{denied ? 1 : 0}),
            .Iterations(#{iterations}),
            .DataValue(#{data_width}'h#{format("%0#{data_width / 4}x", 0x510c_0000 + index)})
          ) i_master_#{index} (
            .clk_i(master_clk[#{index}]), .rst_ni(master_rst_n[#{index}]),
            .axi(normalized_masters[#{index}]), .done_o(master_done[#{index}]),
            .error_o(master_error[#{index}])
          );
        SV
      end.join("\n")
      target_instances = targets.map do |target|
        <<~SV.chomp
          ocn_tb_axi_smoke_memory i_target_#{target.fetch('index')} (
            .clk_i(fabric_clk), .rst_ni(fabric_rst_n), .axi(normalized_targets[#{target.fetch('index')}])
          );
        SV
      end.join("\n")
      declarations = <<~SV
        logic [#{masters.length - 1}:0] master_done;
        logic [#{masters.length - 1}:0] master_error;
        assign master_clk = {#{masters.length}{fabric_clk}};
        always #5 fabric_clk = ~fabric_clk;
        #{master_instances}
        #{target_instances}
      SV
      initial = <<~SV
        initial begin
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
          #{qos_runtime_check}
          $display("SOCGEN_GENERIC_FABRIC_TEMPLATE_ELAB_PASS masters=#{masters.length} targets=#{targets.length} regions=#{regions.length}");
          $display("SOCGEN_GENERIC_FABRIC_TEMPLATE_RUNTIME_PASS masters=#{masters.length} targets=#{targets.length} regions=#{regions.length} acl_recovery=pass");
          $finish;
        end
        initial begin
          ##{watchdog};
          $fatal(1, "generic fabric runtime watchdog expired");
        end
      SV
    else
      declarations = ''
      initial = <<~SV
        initial begin
          $display("SOCGEN_GENERIC_FABRIC_TEMPLATE_ELAB_PASS masters=#{masters.length} targets=#{targets.length} regions=#{regions.length}");
          $finish;
        end
      SV
    end

    <<~SV
      // Generated simulation-only elaboration boundary. Do not edit.
      module socgen_#{name}_fabric_template_smoke;
        logic [#{masters.length - 1}:0] master_clk;
        logic [#{masters.length - 1}:0] master_rst_n;
        logic fabric_clk = 1'b0;
        logic fabric_rst_n;
        logic cfg_awready, cfg_wready, cfg_bvalid, cfg_arready, cfg_rvalid;
        logic [1:0] cfg_bresp, cfg_rresp;
        logic [31:0] cfg_rdata;
        logic fabric_enable, quiesce, cfg_apply, fabric_idle;
        logic [#{masters.length - 1}:0][31:0] master_cfg, decerr_count;
        logic [#{targets.length - 1}:0][31:0] qos_grant_count, qos_max_service_gap, qos_max_age;
        logic [#{masters.length - 1}:0][31:0] qos_promotion_count, qos_budget_blocked_cycles;
        AXI_BUS #(
          .AXI_ADDR_WIDTH(#{address_width}), .AXI_DATA_WIDTH(#{data_width}),
          .AXI_ID_WIDTH(#{local_id_width}), .AXI_USER_WIDTH(1)
        ) normalized_masters [#{masters.length - 1}:0] ();
        AXI_BUS #(
          .AXI_ADDR_WIDTH(#{address_width}), .AXI_DATA_WIDTH(#{data_width}),
          .AXI_ID_WIDTH(#{target_id_width}), .AXI_USER_WIDTH(1)
        ) normalized_targets [#{targets.length - 1}:0] ();
        #{declarations}

        socgen_#{name}_fabric_template i_template (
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

        #{initial}
      endmodule
    SV
  end

  def hex(value)
    format("32'h%08x", value)
  end
end
