# frozen_string_literal: true

# Emits one reusable adapter wrapper per typed endpoint. Endpoint names only
# affect module/port instance names; adapter selection is supplied by the
# capability planner and is independent of project profile names.
module SocgenTypedChainEmitter
  class Error < StandardError; end

  module_function

  def emit_resolved(resolved_ir)
    fabric_ir = resolved_ir.fetch('fabric')
    fabric = {
      data_width: fabric_ir.fetch('data_width'),
      local_id_width: fabric_ir.fetch('local_id_width'),
      target_id_width: fabric_ir.fetch('target_id_width'),
      clock_domain: fabric_ir.fetch('clock_domain'),
      narrow_read_duplicate_lanes: fabric_ir.fetch('narrow_read_duplicate_lanes', false)
    }
    masters = resolved_ir.fetch('masters').to_h do |entry|
      [entry.fetch('name'), entry.fetch('endpoint').merge('resolved_performance' => entry.fetch('performance'))]
    end
    targets = resolved_ir.fetch('targets').to_h do |entry|
      [entry.fetch('name'), entry.fetch('endpoint').merge('resolved_performance' => entry.fetch('performance'))]
    end
    regions = resolved_ir.fetch('regions').map do |region|
      { name: region.fetch('name'), target: region.fetch('target'), start: region.fetch('start'),
        end: region.fetch('end'), access: region.fetch('access') }
    end
    islands = resolved_ir.fetch('islands', [])
    peripherals = resolved_ir.fetch('peripherals', [])
    emit(
      config_name: resolved_ir.fetch('config'), masters: masters, targets: targets,
      master_plans: resolved_ir.fetch('masters').map { |entry| entry.fetch('plan') },
      target_plans: resolved_ir.fetch('targets').map { |entry| entry.fetch('plan') },
      fabric: fabric, regions: regions, islands: islands, peripherals: peripherals,
      management: resolved_ir.fetch('features').fetch('runtime_config', { 'enabled' => false }),
      runtime: resolved_ir.fetch('backend') == 'typed_fabric' &&
               resolved_ir.fetch('verification').fetch('typed_runtime', true),
      runtime_iterations: resolved_ir.fetch('verification').fetch('runtime_iterations', 1),
      runtime_profile: resolved_ir.fetch('verification')
    )
  end

  def emit(config_name:, masters:, targets:, master_plans:, target_plans:, fabric:, regions:,
           islands: [], peripherals: [], management: { 'enabled' => false },
           runtime: false, runtime_iterations: 1, runtime_profile: {})
    files = {}
    island_by_target = islands.to_h { |island| [island.fetch('target'), island] }
    master_plans.each do |plan|
      endpoint = masters.fetch(plan.fetch('id'))
      name = "#{config_name}_master_#{plan.fetch('id')}_chain.sv"
      files[name] = emit_master(config_name, endpoint, plan, fabric)
    end
    target_plans.each do |plan|
      endpoint = targets.fetch(plan.fetch('id'))
      endpoint_regions = regions.select { |region| region.fetch(:target) == plan.fetch('id') }
      island = island_by_target[plan.fetch('id')]
      island_peripherals = if island
                             island.fetch('peripherals').map do |name|
                               peripherals.find do |entry|
                                 entry.fetch('island') == island.fetch('name') && entry.fetch('name') == name
                               end || fail_emit("island #{island.fetch('name')} references unknown peripheral #{name}")
                             end
                           else
                             []
                           end
      name = "#{config_name}_target_#{plan.fetch('id')}_chain.sv"
      files[name] = emit_target(config_name, endpoint, plan, fabric, endpoint_regions,
                                island, island_peripherals)
    end
    top_name = "#{config_name}_typed_fabric_top.sv"
    files[top_name] = emit_top(config_name, masters, targets, master_plans, target_plans, fabric,
                               island_by_target, management)
    smoke_name = "#{config_name}_typed_chain_smoke.sv"
    files[smoke_name] = emit_smoke(config_name, masters, targets, master_plans, target_plans, fabric,
                                  regions, island_by_target, management, runtime, runtime_iterations,
                                  runtime_profile)
    { files: files, smoke_name: smoke_name }
  end

  def emit_top(config_name, masters, targets, master_plans, target_plans, fabric, island_by_target,
               management)
    ports = [
      '    input logic fabric_clk_i', '    input logic fabric_rst_ni',
      '    input logic [ocn_cfg_pkg::OCN_CFG_ADDR_WIDTH-1:0] cfg_awaddr_i',
      '    input logic cfg_awvalid_i', '    output logic cfg_awready_o',
      '    input logic [31:0] cfg_wdata_i', '    input logic [3:0] cfg_wstrb_i',
      '    input logic cfg_wvalid_i', '    output logic cfg_wready_o',
      '    output logic [1:0] cfg_bresp_o', '    output logic cfg_bvalid_o',
      '    input logic cfg_bready_i',
      '    input logic [ocn_cfg_pkg::OCN_CFG_ADDR_WIDTH-1:0] cfg_araddr_i',
      '    input logic cfg_arvalid_i', '    output logic cfg_arready_o',
      '    output logic [31:0] cfg_rdata_o', '    output logic [1:0] cfg_rresp_o',
      '    output logic cfg_rvalid_o', '    input logic cfg_rready_i',
      '    output logic fabric_enable_o', '    output logic quiesce_o',
      '    output logic cfg_apply_pulse_o', '    output logic fabric_idle_o',
      "    output logic [#{master_plans.length - 1}:0][31:0] master_cfg_o",
      "    output logic [#{master_plans.length - 1}:0][31:0] decerr_count_o",
      "    output logic [#{master_plans.length - 1}:0][31:0] master_accepted_count_o",
      "    output logic [#{master_plans.length - 1}:0][31:0] master_completed_count_o",
      "    output logic [#{master_plans.length - 1}:0][31:0] master_outstanding_o",
      "    output logic [#{master_plans.length - 1}:0][31:0] master_outstanding_hwm_o",
      "    output logic [#{master_plans.length - 1}:0][31:0] master_command_stall_cycles_o",
      "    output logic [#{master_plans.length - 1}:0][31:0] master_response_stall_cycles_o",
      "    output logic [#{master_plans.length - 1}:0] master_overflow_status_o",
      "    output logic [#{master_plans.length - 1}:0][31:0] master_command_wait_max_o",
      "    output logic [#{master_plans.length - 1}:0][31:0] master_max_service_gap_o",
      "    output logic [#{master_plans.length - 1}:0][31:0] master_response_error_count_o",
      "    output logic [#{master_plans.length - 1}:0][31:0] master_cdc_high_water_o",
      "    output logic [#{target_plans.length - 1}:0][31:0] target_cdc_high_water_o",
      "    output logic [#{target_plans.length - 1}:0][31:0] target_queue_high_water_o"
    ]
    master_plans.each do |plan|
      id = plan.fetch('id')
      protocol = masters.fetch(id).fetch('protocol').to_s
      ports << "    input logic master_#{id}_clk_i"
      ports << "    input logic master_#{id}_rst_ni"
      ports << (protocol == 'ahb_lite' ? "    OCN_AHB_LITE.Slave master_#{id}" : "    AXI_BUS.Slave master_#{id}")
    end
    target_plans.each do |plan|
      id = plan.fetch('id')
      protocol = targets.fetch(id).fetch('protocol').to_s
      modport = { 'axi4' => 'AXI_BUS.Master', 'ahb_lite' => 'OCN_AHB_LITE.Master',
                  'apb3' => 'OCN_APB3.Master', 'apb4' => 'APB.Master' }.fetch(protocol)
      island = island_by_target[id]
      endpoint_suffix = island ? " [#{island.fetch('peripherals').length - 1}:0]" : ''
      ports << "    input logic target_#{id}_clk_i"
      ports << "    input logic target_#{id}_rst_ni"
      ports << "    #{modport} target_#{id}#{endpoint_suffix}"
    end
    declarations = [
      "  logic [#{master_plans.length - 1}:0] normalized_master_clk;",
      "  logic [#{master_plans.length - 1}:0] normalized_master_rst_n;",
      "  AXI_BUS #(.AXI_ADDR_WIDTH(32), .AXI_DATA_WIDTH(#{fabric.fetch(:data_width)}), .AXI_ID_WIDTH(#{fabric.fetch(:local_id_width)}), .AXI_USER_WIDTH(1)) normalized_masters [#{master_plans.length - 1}:0] ();",
      "  AXI_BUS #(.AXI_ADDR_WIDTH(32), .AXI_DATA_WIDTH(#{fabric.fetch(:data_width)}), .AXI_ID_WIDTH(#{fabric.fetch(:target_id_width)}), .AXI_USER_WIDTH(1)) normalized_targets [#{target_plans.length - 1}:0] ();"
    ]
    instances = []
    management_enabled = management.fetch('enabled', false) == true
    management_master = management_enabled ? management.fetch('authorized_masters').fetch(0) : nil
    if management_enabled
      fail_emit("management master #{management_master} is not in the typed master plan") unless
        master_plans.any? { |plan| plan.fetch('id') == management_master }
      endpoint = masters.fetch(management_master)
      fail_emit("management master #{management_master} must be AXI4") unless endpoint.fetch('protocol') == 'axi4'
      declarations.concat([
        "  AXI_BUS #(.AXI_ADDR_WIDTH(32), .AXI_DATA_WIDTH(#{endpoint.fetch('data_width')}), .AXI_ID_WIDTH(#{endpoint.fetch('id_width')}), .AXI_USER_WIDTH(1)) management_data_axi ();",
        '  logic [ocn_cfg_pkg::OCN_CFG_ADDR_WIDTH-1:0] management_cfg_awaddr, management_cfg_araddr;',
        '  logic management_cfg_awvalid, management_cfg_awready, management_cfg_wvalid, management_cfg_wready;',
        '  logic management_cfg_bvalid, management_cfg_bready, management_cfg_arvalid, management_cfg_arready;',
        '  logic management_cfg_rvalid, management_cfg_rready;',
        '  logic [31:0] management_cfg_wdata, management_cfg_rdata;',
        '  logic [3:0] management_cfg_wstrb;',
        '  logic [1:0] management_cfg_bresp, management_cfg_rresp;'
      ])
    end
    master_plans.each_with_index do |plan, index|
      id = plan.fetch('id')
      protocol = masters.fetch(id).fetch('protocol').to_s
      endpoint_port = protocol == 'ahb_lite' ? 'endpoint_ahb' : 'endpoint_axi'
      endpoint_signal = id == management_master ? 'management_data_axi' : "master_#{id}"
      if id == management_master
        management_end = management.fetch('base_address') + management.fetch('size_bytes')
        instances << <<~SV.chomp
          ocn_axi_management_split #(
            .DataWidth(#{masters.fetch(id).fetch('data_width')}),
            .IdWidth(#{masters.fetch(id).fetch('id_width')}),
            .NarrowReadDuplicateLanes(1'b#{fabric.fetch(:narrow_read_duplicate_lanes, false) ? 1 : 0}),
            .ManagementBase(32'h#{format('%08x', management.fetch('base_address'))}),
            .ManagementEnd(32'h#{format('%08x', management_end)})
          ) i_management_split (
            .source_clk_i(master_#{id}_clk_i), .source_rst_ni(master_#{id}_rst_ni),
            .cfg_clk_i(fabric_clk_i), .cfg_rst_ni(fabric_rst_ni),
            .axi_in(master_#{id}), .data_axi(management_data_axi),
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
        SV
      end
      instances << <<~SV.chomp
        assign normalized_master_clk[#{index}] = fabric_clk_i;
        assign normalized_master_rst_n[#{index}] = fabric_rst_ni;
        socgen_#{config_name}_master_#{id}_chain i_master_#{id} (
          .endpoint_clk_i(master_#{id}_clk_i), .endpoint_rst_ni(master_#{id}_rst_ni),
          .fabric_clk_i(fabric_clk_i), .fabric_rst_ni(fabric_rst_ni),
          .#{endpoint_port}(#{endpoint_signal}), .normalized_axi(normalized_masters[#{index}]),
          .idle_o(), .protocol_error_count_o(), .axi_error_count_o(),
          .posted_axi_error_count_o(), .posted_axi_error_sticky_o(), .posted_write_outstanding_o(),
          .cdc_command_high_water_o(master_cdc_high_water_o[#{index}]));
      SV
    end
    target_plans.each_with_index do |plan, index|
      id = plan.fetch('id')
      protocol = targets.fetch(id).fetch('protocol').to_s
      endpoint_port = protocol == 'axi4' ? 'endpoint_axi' : protocol == 'ahb_lite' ? 'endpoint_ahb' : 'endpoint_apb'
      instances << <<~SV.chomp
        socgen_#{config_name}_target_#{id}_chain i_target_#{id} (
          .fabric_clk_i(fabric_clk_i), .fabric_rst_ni(fabric_rst_ni),
          .endpoint_clk_i(target_#{id}_clk_i), .endpoint_rst_ni(target_#{id}_rst_ni),
          .normalized_axi(normalized_targets[#{index}]), .#{endpoint_port}(target_#{id}),
          .cdc_command_high_water_o(target_cdc_high_water_o[#{index}]),
          .queue_high_water_o(target_queue_high_water_o[#{index}]));
      SV
    end
    cfg_connections = if management_enabled
                        <<~SV.chomp
                          .cfg_awaddr_i(management_cfg_awaddr), .cfg_awvalid_i(management_cfg_awvalid), .cfg_awready_o(management_cfg_awready),
                          .cfg_wdata_i(management_cfg_wdata), .cfg_wstrb_i(management_cfg_wstrb), .cfg_wvalid_i(management_cfg_wvalid), .cfg_wready_o(management_cfg_wready),
                          .cfg_bresp_o(management_cfg_bresp), .cfg_bvalid_o(management_cfg_bvalid), .cfg_bready_i(management_cfg_bready),
                          .cfg_araddr_i(management_cfg_araddr), .cfg_arvalid_i(management_cfg_arvalid), .cfg_arready_o(management_cfg_arready),
                          .cfg_rdata_o(management_cfg_rdata), .cfg_rresp_o(management_cfg_rresp), .cfg_rvalid_o(management_cfg_rvalid), .cfg_rready_i(management_cfg_rready),
                        SV
                      else
                        <<~SV.chomp
                          .cfg_awaddr_i, .cfg_awvalid_i, .cfg_awready_o,
                          .cfg_wdata_i, .cfg_wstrb_i, .cfg_wvalid_i, .cfg_wready_o,
                          .cfg_bresp_o, .cfg_bvalid_o, .cfg_bready_i,
                          .cfg_araddr_i, .cfg_arvalid_i, .cfg_arready_o,
                          .cfg_rdata_o, .cfg_rresp_o, .cfg_rvalid_o, .cfg_rready_i,
                        SV
                      end
    instances << <<~SV.chomp
      socgen_#{config_name}_fabric_template #(
        .EnableRuntimeConfig(EnableRuntimeConfig),
        .InputsAlreadyNormalized(1'b1)
      ) i_fabric (
        .master_clk_i(normalized_master_clk), .master_rst_ni(normalized_master_rst_n),
        .normalized_masters, .fabric_clk_i, .fabric_rst_ni, .normalized_targets,
        #{cfg_connections}
        .fabric_enable_o, .quiesce_o, .cfg_apply_pulse_o, .fabric_idle_o,
        .master_cfg_o, .decerr_count_o,
        .master_accepted_count_o, .master_completed_count_o, .master_outstanding_o,
        .master_outstanding_hwm_o, .master_command_stall_cycles_o,
        .master_response_stall_cycles_o, .master_overflow_status_o,
        .master_command_wait_max_o, .master_max_service_gap_o,
        .master_response_error_count_o,
        .qos_grant_count_o(), .qos_max_service_gap_o(), .qos_max_age_o(),
        .qos_promotion_count_o(), .qos_budget_blocked_cycles_o());
    SV
    <<~SV
      // Generated typed endpoint composition. Do not edit.
      module socgen_#{config_name}_typed_fabric_top #(
        parameter bit EnableRuntimeConfig = 1'b#{management_enabled ? 1 : 0}
      ) (
      #{ports.join(",\n")}
      );
      #{declarations.join("\n")}
      #{instances.join("\n")}
      endmodule
    SV
  end

  def emit_master(config_name, endpoint, plan, fabric)
    id = plan.fetch('id')
    protocol = endpoint.fetch('protocol').to_s
    width = integer(endpoint.fetch('data_width'), "master #{id} width")
    endpoint_id = integer(endpoint.fetch('id_width'), "master #{id} ID width")
    local_id = fabric.fetch(:local_id_width)
    fabric_width = fabric.fetch(:data_width)
    chain = plan.fetch('ingress_adapters')
    performance = endpoint.fetch('resolved_performance')
    ports = [
      '    input logic endpoint_clk_i', '    input logic endpoint_rst_ni',
      '    input logic fabric_clk_i', '    input logic fabric_rst_ni',
      protocol == 'ahb_lite' ? '    OCN_AHB_LITE.Slave endpoint_ahb' : '    AXI_BUS.Slave endpoint_axi',
      '    AXI_BUS.Master normalized_axi',
      '    output logic idle_o', '    output logic [31:0] protocol_error_count_o',
      '    output logic [31:0] axi_error_count_o', '    output logic [31:0] posted_axi_error_count_o',
      '    output logic posted_axi_error_sticky_o', '    output logic [5:0] posted_write_outstanding_o',
      '    output logic [31:0] cdc_command_high_water_o'
    ]
    declarations = []
    instances = []
    source = protocol == 'ahb_lite' ? nil : 'endpoint_axi'
    current_width = width
    current_id = endpoint_id
    current_clock = 'endpoint'
    stage = 0
    cdc_seen = false

    chain.reject { |adapter| adapter == 'direct' }.each do |adapter|
      case adapter
      when 'axi_write_sanitizer'
        fail_emit("master #{id} applies write sanitizer to #{protocol}") unless protocol == 'axi4'
        signal = "stage_axi_#{stage}"
        declarations << axi_decl(signal, current_width, current_id)
        instances << <<~SV.chomp
          ocn_axi_write_sanitizer #(
            .AddrWidth(32), .DataWidth(#{current_width}), .IdWidth(#{current_id}), .UserWidth(1)
          ) i_stage_#{stage}_write_sanitizer (
            .clk_i(#{clock_signal(current_clock)}), .rst_ni(#{reset_signal(current_clock)}),
            .upstream_axi(#{source}), .downstream_axi(#{signal}));
        SV
        source = signal
      when 'ahb_lite_to_axi32'
        fail_emit("master #{id} applies AHB adapter to #{protocol}") unless protocol == 'ahb_lite'
        signal = "stage_axi_#{stage}"
        declarations << axi_decl(signal, 32, local_id)
        instances << <<~SV.chomp
          ocn_ahb_lite_to_axi_master #(
            .AddrWidth(32), .DataWidth(32), .IdWidth(#{local_id}), .SourceId(#{local_id}'d#{plan.fetch('index')}),
            .EnableBurstCoalesce(1'b1),
            .PostedWriteEnable(1'b#{performance.fetch('posted_write_enable') ? 1 : 0}),
            .PostedCommandDepth(#{performance.fetch('posted_write_depth')})
          ) i_stage_#{stage}_ahb_to_axi (
            .clk_i(endpoint_clk_i), .rst_ni(endpoint_rst_ni), .enable_i(1'b1),
            .burst_coalesce_enable_i(1'b1), .counter_clear_i(1'b0), .ahb(endpoint_ahb), .axi(#{signal}),
            .idle_o, .protocol_error_count_o, .axi_error_count_o, .posted_axi_error_count_o,
            .posted_axi_error_sticky_o, .posted_write_outstanding_o
          );
        SV
        source = signal
        current_width = 32
        current_id = local_id
      when 'axi_width_upsizer_32_to_64'
        fail_emit("master #{id} upsizer input is not 32-bit") unless current_width == 32
        signal = "stage_axi_#{stage}"
        declarations << axi_decl(signal, 64, current_id)
        instances << "  ocn_axi_width_upsizer_32_to_64 #(.IdWidth(#{current_id})) i_stage_#{stage}_upsizer (\n    .clk_i(#{clock_signal(current_clock)}), .rst_ni(#{reset_signal(current_clock)}), .axi32(#{source}), .axi64(#{signal}));"
        source = signal
        current_width = 64
      when /\Aaxi_id_adapter_(\d+)_to_(\d+)\z/
        in_id = Regexp.last_match(1).to_i
        out_id = Regexp.last_match(2).to_i
        fail_emit("master #{id} ID adapter input mismatch") unless current_id == in_id
        signal = "stage_axi_#{stage}"
        declarations << axi_decl(signal, current_width, out_id)
        if out_id >= in_id
          instances << "  ocn_axi_id_width_adapter #(.InIdWidth(#{in_id}), .OutIdWidth(#{out_id}), .DataWidth(#{current_width})) i_stage_#{stage}_id (\n    .axi_in(#{source}), .axi_out(#{signal}));"
        else
          max_unique_ids = [1 << out_id, 32].min
          instances << "  ocn_axi_id_remap #(.InIdWidth(#{in_id}), .OutIdWidth(#{out_id}), .DataWidth(#{current_width}), .MaxUniqueIds(#{max_unique_ids})) i_stage_#{stage}_id_remap (\n    .clk_i(#{clock_signal(current_clock)}), .rst_ni(#{reset_signal(current_clock)}), .axi_in(#{source}), .axi_out(#{signal}));"
        end
        source = signal
        current_id = out_id
      when 'axi_ingress_cdc'
        signal = "stage_axi_#{stage}"
        declarations << axi_decl(signal, current_width, current_id)
        instances << <<~SV.chomp
          ocn_axi_ingress_cdc #(
            .IdWidth(#{current_id}), .DataWidth(#{current_width}),
            .LogDepth(#{performance.fetch('cdc_log_depth')}),
            .SyncStages(#{performance.fetch('cdc_sync_stages')})
          ) i_stage_#{stage}_cdc (
            .src_clk_i(endpoint_clk_i), .src_rst_ni(endpoint_rst_ni), .counter_clear_i(1'b0),
            .src_axi(#{source}), .fabric_clk_i(fabric_clk_i), .fabric_rst_ni(fabric_rst_ni),
            .fabric_axi(#{signal}), .command_fifo_hwm_o(cdc_command_high_water_o),
            .source_wait_cycles_o(), .destination_command_wait_cycles_o(),
            .destination_response_wait_cycles_o(), .destination_clock_active_o(),
            .destination_clear_pending_o(), .overflow_sticky_o());
        SV
        cdc_seen = true
        source = signal
        current_clock = 'fabric'
      when 'axi_register_slice'
        signal = "stage_axi_#{stage}"
        declarations << axi_decl(signal, current_width, current_id)
        instances << "  axi_cut_intf #(.BYPASS(1'b0), .ADDR_WIDTH(32), .DATA_WIDTH(#{current_width}), .ID_WIDTH(#{current_id}), .USER_WIDTH(1)) i_stage_#{stage}_slice (\n    .clk_i(#{clock_signal(current_clock)}), .rst_ni(#{reset_signal(current_clock)}), .in(#{source}), .out(#{signal}));"
        source = signal
      else
        fail_emit("master #{id} has unsupported emitted adapter #{adapter}")
      end
      stage += 1
    end
    fail_emit("master #{id} chain does not reach normalized AXI") unless
      source && current_width == fabric_width && current_id == local_id
    if protocol != 'ahb_lite'
      instances << "  assign idle_o = 1'b1;\n  assign protocol_error_count_o = '0;\n  assign axi_error_count_o = '0;\n  assign posted_axi_error_count_o = '0;\n  assign posted_axi_error_sticky_o = 1'b0;\n  assign posted_write_outstanding_o = '0;"
    end
    instances << "  assign cdc_command_high_water_o = '0;" unless cdc_seen
    instances << "  `AXI_ASSIGN(normalized_axi, #{source})"
    <<~SV
      // Generated capability-driven ingress chain. Do not edit.
      module socgen_#{config_name}_master_#{id}_chain(
      #{ports.join(",\n")}
      );
      #{declarations.join("\n")}
      #{instances.join("\n")}
        initial $display("SOCGEN_TYPED_MASTER_CHAIN_PASS endpoint=#{id} adapters=#{chain.join('|')}");
      endmodule
    SV
  end

  def emit_target(config_name, endpoint, plan, fabric, regions, island = nil, peripherals = [])
    id = plan.fetch('id')
    protocol = endpoint.fetch('protocol').to_s
    endpoint_width = integer(endpoint.fetch('data_width'), "target #{id} width")
    endpoint_id = integer(endpoint.fetch('id_width', 0), "target #{id} ID width")
    fabric_width = fabric.fetch(:data_width)
    target_id = fabric.fetch(:target_id_width)
    chain = plan.fetch('target_adapters')
    performance = endpoint.fetch('resolved_performance')
    # Older valid profiles describe a single APB island only through target
    # regions. Keep explicit island windows authoritative, but derive the
    # equivalent bridge acceptance map when they are omitted.
    if island && island.fetch('windows').empty?
      island = island.merge('windows' => regions.map do |region|
        { 'start' => region.fetch(:start), 'end' => region.fetch(:end) }
      end)
    end
    endpoint_suffix = island ? " [#{island.fetch('peripherals').length - 1}:0]" : ''
    endpoint_port = case protocol
                    when 'axi4' then '    AXI_BUS.Master endpoint_axi'
                    when 'ahb_lite' then '    OCN_AHB_LITE.Master endpoint_ahb'
                    when 'apb3' then "    OCN_APB3.Master endpoint_apb#{endpoint_suffix}"
                    when 'apb4' then "    APB.Master endpoint_apb#{endpoint_suffix}"
                    else fail_emit("target #{id} has unsupported protocol #{protocol}")
                    end
    ports = ['    input logic fabric_clk_i', '    input logic fabric_rst_ni',
             '    input logic endpoint_clk_i', '    input logic endpoint_rst_ni',
             '    AXI_BUS.Slave normalized_axi', endpoint_port,
             '    output logic [31:0] cdc_command_high_water_o',
             '    output logic [31:0] queue_high_water_o']
    declarations = []
    instances = []
    source = 'normalized_axi'
    current_width = fabric_width
    current_id = target_id
    current_clock = 'fabric'
    stage = 0
    queue_seen = false
    cdc_seen = false
    range_start = regions.map { |region| region.fetch(:start) }.min || 0
    range_end = regions.map { |region| region.fetch(:end) }.max || (1 << 32)

    chain.reject { |adapter| adapter == 'direct' }.each do |adapter|
      case adapter
      when 'axi_target_cdc'
        signal = "stage_axi_#{stage}"
        declarations << axi_decl(signal, current_width, current_id)
        instances << <<~SV.chomp
          ocn_axi_ingress_cdc #(
            .IdWidth(#{current_id}), .DataWidth(#{current_width}),
            .LogDepth(#{performance.fetch('cdc_log_depth')}),
            .SyncStages(#{performance.fetch('cdc_sync_stages')})
          ) i_stage_#{stage}_cdc (
            .src_clk_i(fabric_clk_i), .src_rst_ni(fabric_rst_ni), .counter_clear_i(1'b0),
            .src_axi(#{source}), .fabric_clk_i(endpoint_clk_i), .fabric_rst_ni(endpoint_rst_ni),
            .fabric_axi(#{signal}), .command_fifo_hwm_o(cdc_command_high_water_o),
            .source_wait_cycles_o(), .destination_command_wait_cycles_o(),
            .destination_response_wait_cycles_o(), .destination_clock_active_o(),
            .destination_clear_pending_o(), .overflow_sticky_o());
        SV
        cdc_seen = true
        source = signal
        current_clock = 'endpoint'
      when 'axi_register_slice'
        signal = "stage_axi_#{stage}"
        declarations << axi_decl(signal, current_width, current_id)
        instances << "  axi_cut_intf #(.BYPASS(1'b0), .ADDR_WIDTH(32), .DATA_WIDTH(#{current_width}), .ID_WIDTH(#{current_id}), .USER_WIDTH(1)) i_stage_#{stage}_slice (\n    .clk_i(#{clock_signal(current_clock)}), .rst_ni(#{reset_signal(current_clock)}), .in(#{source}), .out(#{signal}));"
        source = signal
      when 'axi_b_response_slice'
        signal = "stage_axi_#{stage}"
        declarations << axi_decl(signal, current_width, current_id)
        instances << "  axi_cut_intf #(.BYPASS(1'b0), .BYPASS_AW(1'b1), .BYPASS_W(1'b1), .BYPASS_AR(1'b1), .BYPASS_R(1'b1), .ADDR_WIDTH(32), .DATA_WIDTH(#{current_width}), .ID_WIDTH(#{current_id}), .USER_WIDTH(1)) i_stage_#{stage}_b_slice (\n    .clk_i(#{clock_signal(current_clock)}), .rst_ni(#{reset_signal(current_clock)}), .in(#{source}), .out(#{signal}));"
        source = signal
      when 'axi_transaction_fifo'
        signal = "stage_axi_#{stage}"
        declarations << axi_decl(signal, current_width, current_id)
        instances << "  ocn_axi_transaction_fifo #(.DataWidth(#{current_width}), .IdWidth(#{current_id}), .Depth(#{performance.fetch('queue_depth')})) i_stage_#{stage}_queue (\n    .clk_i(#{clock_signal(current_clock)}), .rst_ni(#{reset_signal(current_clock)}), .axi_in(#{source}), .axi_out(#{signal}), .command_high_water_o(queue_high_water_o));"
        queue_seen = true
        source = signal
      when 'axi_burst_limiter'
        signal = "stage_axi_#{stage}"
        declarations << axi_decl(signal, current_width, current_id)
        max_beats = plan.fetch('capabilities').fetch('max_burst_length').to_i
        if chain.include?('axi_width_downsizer_64_to_32') && current_width > endpoint_width
          # A full-width source beat expands by the width ratio. Keep every
          # downstream AXI segment within the architectural 256-beat limit.
          max_beats = [max_beats, 256 / (current_width / endpoint_width)].min
        end
        max_len = [max_beats - 1, 0].max
        instances << "  ocn_axi_burst_limit #(.IdWidth(#{current_id}), .DataWidth(#{current_width}), .MaxLen(8'd#{max_len}), .CutPath(1'b1), .CutMonitorPath(1'b1)) i_stage_#{stage}_limit (\n    .clk_i(#{clock_signal(current_clock)}), .rst_ni(#{reset_signal(current_clock)}), .axi_in(#{source}), .axi_out(#{signal}));"
        source = signal
      when 'axi_burst_splitter'
        # AXI-to-AXI-Lite below performs the actual per-beat split and first-error aggregation.
      when 'axi_width_downsizer_64_to_32'
        fail_emit("target #{id} downsizer input is not 64-bit") unless current_width == 64
        signal = "stage_axi_#{stage}"
        declarations << axi_decl(signal, 32, current_id)
        duplicate_lanes = fabric.fetch(:narrow_read_duplicate_lanes, false) ? "1'b1" : "1'b0"
        instances << "  ocn_axi_width_downsizer_64_to_32 #(.IdWidth(#{current_id}), .NarrowReadDuplicateLanes(#{duplicate_lanes})) i_stage_#{stage}_down (\n    .clk_i(#{clock_signal(current_clock)}), .rst_ni(#{reset_signal(current_clock)}), .axi64(#{source}), .axi32(#{signal}));"
        source = signal
        current_width = 32
      when /\Aaxi_id_adapter_(\d+)_to_(\d+)\z/
        in_id = Regexp.last_match(1).to_i
        out_id = Regexp.last_match(2).to_i
        fail_emit("target #{id} ID adapter input mismatch") unless current_id == in_id
        signal = "stage_axi_#{stage}"
        declarations << axi_decl(signal, current_width, out_id)
        if out_id >= in_id
          instances << "  ocn_axi_id_width_adapter #(.InIdWidth(#{in_id}), .OutIdWidth(#{out_id}), .DataWidth(#{current_width})) i_stage_#{stage}_id (\n    .axi_in(#{source}), .axi_out(#{signal}));"
        else
          max_unique_ids = [1 << out_id, 32].min
          instances << "  ocn_axi_id_remap #(.InIdWidth(#{in_id}), .OutIdWidth(#{out_id}), .DataWidth(#{current_width}), .MaxUniqueIds(#{max_unique_ids})) i_stage_#{stage}_id_remap (\n    .clk_i(#{clock_signal(current_clock)}), .rst_ni(#{reset_signal(current_clock)}), .axi_in(#{source}), .axi_out(#{signal}));"
        end
        source = signal
        current_id = out_id
      when 'axi_to_ahb_lite'
        instances << "  ocn_axi_to_ahb_lite #(.DataWidth(#{current_width}), .IdWidth(#{current_id})) i_stage_#{stage}_ahb (\n    .clk_i(#{clock_signal(current_clock)}), .rst_ni(#{reset_signal(current_clock)}), .axi(#{source}), .ahb(endpoint_ahb));"
        source = nil
      when 'axi_to_axi_lite'
        signal = "stage_lite_#{stage}"
        declarations << "  AXI_LITE #(.AXI_ADDR_WIDTH(32), .AXI_DATA_WIDTH(32)) #{signal} ();"
        instances << <<~SV.chomp
          ocn_axi_to_axi_lite_single #(
            .IdWidth(#{current_id}), .EnforceBurstRange(1'b1),
            .TargetStartAddr(32'h#{format('%08x', range_start)}), .TargetEndAddr(32'h#{format('%08x', range_end)})
          ) i_stage_#{stage}_lite (
            .clk_i(#{clock_signal(current_clock)}), .rst_ni(#{reset_signal(current_clock)}),
            .axi(#{source}), .axi_lite(#{signal}));
        SV
        source = signal
      when 'axi_lite_to_apb4_cdc'
        if island
          declarations << island_maps(island, peripherals)
          instances << multislave_apb_instance('apb4', stage, source, current_clock, island, peripherals,
                                                performance.fetch('cdc_log_depth'))
        else
          declarations << "  typedef axi_pkg::xbar_rule_32_t rule_t;\n  localparam rule_t [0:0] EndpointMap = '{'{idx: 0, start_addr: 32'h#{format('%08x', range_start)}, end_addr: 32'h#{format('%08x', range_end)}}};"
          instances << "  ocn_axi_lite_apb4_cdc_island #(.CdcLogDepth(#{performance.fetch('cdc_log_depth')}), .rule_t(rule_t)) i_stage_#{stage}_apb4 (\n    .fabric_clk_i(#{clock_signal(current_clock)}), .fabric_rst_ni(#{reset_signal(current_clock)}), .axi_lite(#{source}),\n    .periph_clk_i(endpoint_clk_i), .periph_rst_ni(endpoint_rst_ni), .apb_target(endpoint_apb), .addr_map_i(EndpointMap));"
        end
        source = nil
      when 'axi_lite_to_apb3_cdc'
        if island
          declarations << island_maps(island, peripherals)
          instances << multislave_apb_instance('apb3', stage, source, current_clock, island, peripherals,
                                                performance.fetch('cdc_log_depth'))
        else
          declarations << "  typedef axi_pkg::xbar_rule_32_t rule_t;\n  localparam rule_t [0:0] EndpointMap = '{'{idx: 0, start_addr: 32'h#{format('%08x', range_start)}, end_addr: 32'h#{format('%08x', range_end)}}};\n  OCN_APB3 #(.ADDR_WIDTH(32), .DATA_WIDTH(32)) endpoint_targets [0:0] ();"
          instances << <<~SV.chomp
          ocn_axi_lite_apb3_multislave_cdc_island #(
            .NumTargets(1), .NumAddrRules(1), .NumIslandAddrRules(1),
            .CdcLogDepth(#{performance.fetch('cdc_log_depth')}), .rule_t(rule_t)
          ) i_stage_#{stage}_apb3 (
            .fabric_clk_i(#{clock_signal(current_clock)}), .fabric_rst_ni(#{reset_signal(current_clock)}),
            .axi_lite(#{source}), .periph_clk_i(endpoint_clk_i), .periph_rst_ni(endpoint_rst_ni),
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
        SV
        end
        source = nil
      else
        fail_emit("target #{id} has unsupported emitted adapter #{adapter}")
      end
      stage += 1
    end
    if protocol == 'axi4'
      fail_emit("target #{id} chain does not reach endpoint AXI") unless
        source && current_width == endpoint_width && current_id == endpoint_id
      instances << "  `AXI_ASSIGN(endpoint_axi, #{source})"
    else
      fail_emit("target #{id} chain did not terminate at #{protocol}") if source
    end
    instances << "  assign queue_high_water_o = '0;" unless queue_seen
    instances << "  assign cdc_command_high_water_o = '0;" unless cdc_seen
    <<~SV
      // Generated capability-driven target chain. Do not edit.
      module socgen_#{config_name}_target_#{id}_chain(
      #{ports.join(",\n")}
      );
      #{declarations.join("\n")}
      #{instances.join("\n")}
        initial $display("SOCGEN_TYPED_TARGET_CHAIN_PASS endpoint=#{id} adapters=#{chain.join('|')}");
      endmodule
    SV
  end

  def emit_smoke(config_name, masters, targets, master_plans, target_plans, fabric, regions,
                 island_by_target, management, runtime,
                 runtime_iterations, runtime_profile)
    declarations = []
    runtime_mode = runtime_profile.fetch('runtime_mode', 'sequential').to_s
    runtime_window = integer(runtime_profile.fetch('runtime_window', 1), 'verification.runtime_window')
    runtime_burst_length = integer(runtime_profile.fetch('runtime_burst_length', 1),
                                   'verification.runtime_burst_length')
    runtime_target_stall = integer(runtime_profile.fetch('runtime_target_stall_cycles', 0),
                                   'verification.runtime_target_stall_cycles')
    runtime_response_backpressure = integer(
      runtime_profile.fetch('runtime_response_backpressure_period', 0),
      'verification.runtime_response_backpressure_period'
    )
    runtime_aw_w_gap = integer(runtime_profile.fetch('runtime_aw_w_gap_cycles', 0),
                               'verification.runtime_aw_w_gap_cycles')
    runtime_response_backpressure_cycles = integer(
      runtime_profile.fetch('runtime_response_backpressure_cycles', 0),
      'verification.runtime_response_backpressure_cycles'
    )
    outstanding_runtime = %w[outstanding_read outstanding_write].include?(runtime_mode)
    protocol_runtime = runtime_mode == 'write_protocol'
    performance_runtime = outstanding_runtime || protocol_runtime
    performance_target_cdc = performance_runtime && target_plans.any? do |plan|
      plan.fetch('target_adapters').include?('axi_target_cdc')
    end
    management_master_names = management.fetch('enabled', false) ?
      management.fetch('authorized_masters') : []
    management_async_master_names = master_plans.filter_map do |plan|
      endpoint = masters.fetch(plan.fetch('id'))
      next unless management_master_names.include?(endpoint.fetch('name'))
      next unless plan.fetch('ingress_adapters').include?('axi_ingress_cdc')

      endpoint.fetch('name')
    end
    management_runtime = management.fetch('enabled', false) == true
    fabric_reset = management_runtime ? 'fabric_rst_n' : 'rst_n'
    top_ports = [
      '.fabric_clk_i(clk)', ".fabric_rst_ni(#{fabric_reset})",
      ".cfg_awaddr_i('0)", ".cfg_awvalid_i(1'b0)", '.cfg_awready_o()',
      ".cfg_wdata_i('0)", ".cfg_wstrb_i('0)", ".cfg_wvalid_i(1'b0)", '.cfg_wready_o()',
      '.cfg_bresp_o()', '.cfg_bvalid_o()', ".cfg_bready_i(1'b0)",
      ".cfg_araddr_i('0)", ".cfg_arvalid_i(1'b0)", '.cfg_arready_o()',
      '.cfg_rdata_o()', '.cfg_rresp_o()', '.cfg_rvalid_o()', ".cfg_rready_i(1'b0)",
      '.fabric_enable_o()', '.quiesce_o()', '.cfg_apply_pulse_o()', '.fabric_idle_o()',
      '.master_cfg_o()', '.decerr_count_o()',
      '.master_cdc_high_water_o(master_cdc_high_water)',
      '.target_cdc_high_water_o(target_cdc_high_water)',
      '.target_queue_high_water_o(target_queue_high_water)'
    ]
    declarations << "  logic [#{master_plans.length - 1}:0][31:0] master_cdc_high_water;"
    declarations << "  logic [#{target_plans.length - 1}:0][31:0] target_cdc_high_water;"
    declarations << "  logic [#{target_plans.length - 1}:0][31:0] target_queue_high_water;"
    master_plans.each do |plan|
      id = plan.fetch('id')
      endpoint = masters.fetch(id)
      protocol = endpoint.fetch('protocol').to_s
      declarations << if protocol == 'ahb_lite'
                        "  OCN_AHB_LITE #(.ADDR_WIDTH(32), .DATA_WIDTH(32)) master_#{id}_endpoint ();"
                      else
                        axi_decl("master_#{id}_endpoint", endpoint.fetch('data_width'), endpoint.fetch('id_width'))
                      end
      endpoint_clock = if management_async_master_names.include?(endpoint.fetch('name'))
                         'management_clk'
                       elsif performance_runtime
                         'runtime_source_clk'
                       else
                         'clk'
                       end
      endpoint_reset = management_async_master_names.include?(endpoint.fetch('name')) ?
        'management_rst_n' : fabric_reset
      top_ports.concat([".master_#{id}_clk_i(#{endpoint_clock})", ".master_#{id}_rst_ni(#{endpoint_reset})", ".master_#{id}(master_#{id}_endpoint)"])
    end
    target_plans.each do |plan|
      id = plan.fetch('id')
      endpoint = targets.fetch(id)
      protocol = endpoint.fetch('protocol').to_s
      island = island_by_target[id]
      endpoint_suffix = island ? " [#{island.fetch('peripherals').length - 1}:0]" : ''
      case protocol
             when 'axi4'
               declarations << axi_decl("target_#{id}_endpoint", endpoint.fetch('data_width'), endpoint.fetch('id_width', 0))
             when 'ahb_lite'
               declarations << "  OCN_AHB_LITE #(.ADDR_WIDTH(32), .DATA_WIDTH(32)) target_#{id}_endpoint ();"
             when 'apb3'
               declarations << "  OCN_APB3 #(.ADDR_WIDTH(32), .DATA_WIDTH(32)) target_#{id}_endpoint#{endpoint_suffix} ();"
             when 'apb4'
               declarations << "  APB #(.ADDR_WIDTH(32), .DATA_WIDTH(32)) target_#{id}_endpoint#{endpoint_suffix} ();"
             end
      endpoint_clock = if performance_runtime && plan.fetch('target_adapters').include?('axi_target_cdc')
                         'runtime_target_clk'
                       else
                         'clk'
                       end
      top_ports.concat([".target_#{id}_clk_i(#{endpoint_clock})", ".target_#{id}_rst_ni(#{fabric_reset})", ".target_#{id}(target_#{id}_endpoint)"])
    end
    runtime_declarations = ''
    runtime_instances = ''
    runtime_watchdog_ns = [2_000_000,
                           runtime_iterations * runtime_burst_length *
                             (runtime_target_stall + runtime_window + 100) * 10].max
    runtime_completion = <<~SV
      repeat (4) @(posedge clk);
      $display("SOCGEN_TYPED_CHAIN_SMOKE_PASS masters=#{master_plans.length} targets=#{target_plans.length}");
      $finish;
    SV
    if runtime
      runtime_master = master_plans.find do |plan|
        endpoint = masters.fetch(plan.fetch('id'))
        management_authorized = !management.fetch('enabled', false) ||
          management.fetch('authorized_masters').include?(endpoint.fetch('name'))
        management_authorized && endpoint.fetch('protocol').to_s == 'axi4' &&
          integer(endpoint.fetch('data_width'), 'runtime master width') == fabric.fetch(:data_width) &&
          integer(endpoint.fetch('id_width'), 'runtime master ID') == fabric.fetch(:local_id_width)
      end
      fail_emit('typed runtime requires one native fabric-width AXI master') unless runtime_master
      master_id = runtime_master.fetch('id')
      master_index = master_plans.index(runtime_master)
      management_async_runtime = management_async_master_names.include?(
        masters.fetch(master_id).fetch('name')
      )
      runtime_clock = if management_async_runtime
                        'management_clk'
                      elsif performance_runtime
                        'runtime_source_clk'
                      else
                        'clk'
                      end
      runtime_reset = management_async_runtime ? 'management_rst_n' : fabric_reset
      selected_region = runtime_profile['runtime_region']
      runtime_region = if selected_region
                         regions.find { |region| region.fetch(:name) == selected_region }
                       else
                         regions.find do |region|
                           endpoint = targets.fetch(region.fetch(:target))
                           region.fetch(:access).include?(master_id) && endpoint.fetch('protocol').to_s == 'axi4'
                         end
                       end
      fail_emit("typed runtime region #{selected_region} is absent") if selected_region && !runtime_region
      fail_emit("typed runtime master #{master_id} lacks a target region") unless runtime_region
      unless runtime_region.fetch(:access).include?(master_id)
        fail_emit("typed runtime master #{master_id} cannot access region #{runtime_region.fetch(:name)}")
      end
      boot_invariant = management.fetch('enabled', false) &&
        !management.fetch('boot_regions').empty?
      boot_region_index = if boot_invariant
                            boot_name = management.fetch('boot_regions').first
                            regions.index { |region| region.fetch(:name) == boot_name } ||
                              fail_emit("management boot region #{boot_name} is absent from the typed region plan")
                          else
                            0
                          end
      target_id = runtime_region.fetch(:target)
      target_index = target_plans.index { |plan| plan.fetch('id') == target_id }
      runtime_target_plan = target_plans.fetch(target_index)
      runtime_target_protocol = targets.fetch(target_id).fetch('protocol').to_s
      if performance_runtime && runtime_target_protocol != 'axi4'
        fail_emit("#{runtime_mode} runtime requires an AXI target region")
      end
      runtime_target_clock = if performance_runtime &&
                                runtime_target_plan.fetch('target_adapters').include?('axi_target_cdc')
                               'runtime_target_clk'
                             else
                               'clk'
                             end
      address = runtime_region.fetch(:start)
      runtime_data = 0x7479_7065_6400_0001 & ((1 << fabric.fetch(:data_width)) - 1)
      endpoint_width = integer(targets.fetch(target_id).fetch('data_width'), 'runtime target data width')
      if runtime_target_protocol != 'axi4' && endpoint_width < fabric.fetch(:data_width)
        lane = runtime_data & ((1 << endpoint_width) - 1)
        runtime_data = (fabric.fetch(:data_width) / endpoint_width).times.reduce(0) do |value, lane_index|
          value | (lane << (lane_index * endpoint_width))
        end
      end
      unauthorized_ahb = if management.fetch('enabled', false)
                           master_plans.find do |plan|
                             endpoint = masters.fetch(plan.fetch('id'))
                             endpoint.fetch('protocol').to_s == 'ahb_lite' &&
                               !management.fetch('authorized_masters').include?(endpoint.fetch('name'))
                           end
                         end
      runtime_declarations = '  logic runtime_done, runtime_error;'
      if performance_runtime
        runtime_declarations += <<~SV

            logic [7:0] runtime_target_last_aw_len, runtime_target_last_ar_len;
            logic [31:0] runtime_target_write_bursts, runtime_target_read_bursts;
            logic [31:0] runtime_target_write_beats, runtime_target_read_beats;
        SV
      end
      if outstanding_runtime
        fail_emit("#{runtime_mode} runtime is incompatible with management bootstrap") if
          management.fetch('enabled', false)
        master_performance = masters.fetch(master_id).fetch('resolved_performance')
        capacity_key = runtime_mode == 'outstanding_write' ? 'max_write_outstanding' : 'max_read_outstanding'
        capacity_name = runtime_mode == 'outstanding_write' ? 'write' : 'read'
        fail_emit("runtime window #{runtime_window} exceeds master #{master_id} #{capacity_name} capacity") if
          runtime_window > master_performance.fetch(capacity_key)
        fail_emit("runtime window #{runtime_window} exceeds master #{master_id} ID capacity") if
          runtime_window > (1 << integer(masters.fetch(master_id).fetch('id_width'), 'runtime master ID width'))
        master_capabilities = runtime_master.fetch('capabilities')
        target_capabilities = runtime_target_plan.fetch('capabilities')
        if runtime_burst_length > integer(master_capabilities.fetch('max_burst_length'),
                                          "master #{master_id} max burst length")
          fail_emit("runtime burst length #{runtime_burst_length} exceeds master #{master_id} capability")
        end
        if runtime_burst_length > integer(target_capabilities.fetch('max_burst_length'),
                                          "target #{target_id} max burst length")
          fail_emit("runtime burst length #{runtime_burst_length} exceeds target #{target_id} capability")
        end
        if runtime_burst_length > 1 &&
           (!master_capabilities.fetch('burst_types').include?('incr') ||
            !target_capabilities.fetch('burst_types').include?('incr'))
          fail_emit("runtime multi-beat INCR burst is unsupported on #{master_id}->#{target_id}")
        end
        runtime_declarations += <<~SV

            logic [63:0] runtime_average_latency;
            logic [31:0] runtime_p99_latency, runtime_max_latency, runtime_max_outstanding;
        SV
        if runtime_mode == 'outstanding_write'
          runtime_declarations += "  logic [31:0] runtime_max_aw_ahead;\n"
          runtime_master_module = 'ocn_tb_axi_write_outstanding_master'
        else
          runtime_master_module = 'ocn_tb_axi_read_outstanding_master'
        end
        runtime_master_watchdog = [[10_000_000,
                                    runtime_iterations * runtime_burst_length *
                                      (runtime_target_stall + 64) * 10].max,
                                   0xffff_ffff].min
        runtime_master_parameters = <<~SV.chomp
          .AddrWidth(32), .DataWidth(#{fabric.fetch(:data_width)}), .IdWidth(#{fabric.fetch(:local_id_width)}),
          .BaseAddress(32'h#{format('%08x', address)}), .Iterations(#{runtime_iterations}),
          .Window(#{runtime_window}), .BurstLength(#{runtime_burst_length}),
          .ResponseBackpressurePeriod(#{runtime_response_backpressure}),
          #{runtime_mode == 'outstanding_write' ? ".AwWGapCycles(#{runtime_aw_w_gap})," : ''}
          #{runtime_mode == 'outstanding_write' ? ".ResponseBackpressureCycles(#{runtime_response_backpressure_cycles})," : ''}
          .WatchdogCycles(#{runtime_master_watchdog})
        SV
      elsif protocol_runtime
        runtime_master_module = 'ocn_tb_axi_write_protocol_master'
        runtime_master_parameters = <<~SV.chomp
          .AddrWidth(32), .DataWidth(#{fabric.fetch(:data_width)}), .IdWidth(#{fabric.fetch(:local_id_width)}),
          .GoodAddress(32'h#{format('%08x', address)}),
          .ErrorAddress(32'h#{format('%08x', address + 0x100)}), .DeniedAddress(32'hf0000000)
        SV
      else
        runtime_master_module = management.fetch('enabled', false) ?
          'ocn_tb_axi_runtime_config_master' : 'ocn_tb_axi_smoke_master'
        runtime_master_parameters = if management.fetch('enabled', false)
                                    <<~SV.chomp
                                      .AddrWidth(32), .DataWidth(#{fabric.fetch(:data_width)}), .IdWidth(#{fabric.fetch(:local_id_width)}),
                                      .NumRegions(#{regions.length}), .MasterIndex(#{master_index}),
                                      .TestBootInvariant(1'b#{boot_invariant ? 1 : 0}), .BootRegionIndex(#{boot_region_index}),
                                      .ExternalBoundaryAfterEnable(1'b#{boot_invariant ? 0 : 1}),
                                      .ManagementBase(32'h#{format('%08x', management.fetch('base_address'))}),
                                      .ManagementSize(#{management.fetch('size_bytes')}),
                                      .DataAddress(32'h#{format('%08x', address)}), .Iterations(#{runtime_iterations}),
                                      .DataValue(#{fabric.fetch(:data_width)}'h#{format("%0#{fabric.fetch(:data_width) / 4}x", runtime_data)})
                                    SV
                                  else
                                    <<~SV.chomp
                                      .AddrWidth(32), .DataWidth(#{fabric.fetch(:data_width)}), .IdWidth(#{fabric.fetch(:local_id_width)}),
                                      .AllowedAddr(32'h#{format('%08x', address)}), .DeniedAddr('0), .TestDenied(1'b0),
                                      .Iterations(#{runtime_iterations}),
                                      .DataValue(#{fabric.fetch(:data_width)}'h#{format("%0#{fabric.fetch(:data_width) / 4}x", runtime_data)})
                                    SV
                                  end
      end
      runtime_metric_ports = if outstanding_runtime
                               <<~SV.chomp
                                 .average_latency_cycles_o(runtime_average_latency),
                                 .p99_latency_cycles_o(runtime_p99_latency),
                                 .max_latency_cycles_o(runtime_max_latency),
                                 .max_outstanding_o(runtime_max_outstanding),
                                 #{runtime_mode == 'outstanding_write' ? '.max_aw_ahead_o(runtime_max_aw_ahead),' : ''}
                               SV
                             else
                               ''
                             end
      runtime_target_error_ports = if protocol_runtime
                                     <<~SV.chomp
                                       .error_enable_i(1'b1),
                                       .error_address_i(32'h#{format('%08x', address + 0x100)}),
                                       .error_address_mask_i(32'hffff_ffff),
                                     SV
                                   else
                                     ".error_enable_i(1'b0),\n      .error_address_i('0),\n      .error_address_mask_i('0),"
                                   end
      runtime_target_instance = if performance_runtime
                                  <<~SV.chomp
                                    ocn_tb_axi_burst_memory #(
                                      .MemWords(65536), .StallCycles(#{runtime_target_stall}), .ErrorAddressMask('0)
                                    ) i_runtime_target (
                                      .clk_i(#{runtime_target_clock}), .rst_ni(#{fabric_reset}), .axi(target_#{target_id}_endpoint),
                                      .last_aw_len_o(runtime_target_last_aw_len),
                                      .last_ar_len_o(runtime_target_last_ar_len),
                                      .last_aw_cache_o(), .last_aw_prot_o(),
                                      .last_ar_cache_o(), .last_ar_prot_o(),
                                      .write_burst_count_o(runtime_target_write_bursts),
                                      .write_beat_count_o(runtime_target_write_beats),
                                      .read_burst_count_o(runtime_target_read_bursts),
                                      .read_beat_count_o(runtime_target_read_beats), #{runtime_target_error_ports}
                                      .stall_override_enable_i(1'b0),
                                      .stall_cycles_i('0), .wait_enable_i(1'b0), .wait_address_i('0),
                                      .wait_address_mask_i('0), .wait_cycles_i('0), .b_delay_enable_i(1'b0),
                                      .b_delay_cycles_i('0), .force_b_id_enable_i(1'b0), .force_b_id_i('0),
                                      .force_r_last_enable_i(1'b0), .force_r_last_value_i(1'b0),
                                      .force_r_id_enable_i(1'b0), .force_r_id_i('0), .random_wait_enable_i(1'b0),
                                      .random_wait_seed_i(32'h1), .random_wait_mode_i('0), .rlast_fault_mode_i('0));
                                  SV
                                elsif runtime_target_protocol == 'axi4'
                                  <<~SV.chomp
                                    ocn_tb_axi_smoke_memory i_runtime_target (
                                      .clk_i(#{runtime_target_clock}), .rst_ni(#{fabric_reset}), .axi(target_#{target_id}_endpoint));
                                  SV
                                elsif %w[apb3 apb4].include?(runtime_target_protocol)
                                  island = island_by_target.fetch(target_id)
                                  responder = runtime_target_protocol == 'apb3' ?
                                    'ocn_platform_apb3_reg_target' : 'ocn_platform_apb4_reg_target'
                                  <<~SV.chomp
                                    for (genvar runtime_apb_index = 0;
                                         runtime_apb_index < #{island.fetch('peripherals').length};
                                         runtime_apb_index++) begin : gen_runtime_apb_target
                                      #{responder} #(.ReadyDelay(1)) i_runtime_target (
                                        .clk_i(#{runtime_target_clock}), .rst_ni(#{fabric_reset}),
                                        .apb(target_#{target_id}_endpoint[runtime_apb_index]));
                                    end
                                  SV
                                elsif runtime_target_protocol == 'ahb_lite'
                                  <<~SV.chomp
                                    ocn_platform_ahb_lite_reg_target i_runtime_target (
                                      .clk_i(#{runtime_target_clock}), .rst_ni(#{fabric_reset}),
                                      .ahb(target_#{target_id}_endpoint));
                                  SV
                                else
                                  fail_emit("typed sequential runtime target protocol #{runtime_target_protocol} is unsupported")
                                end
      runtime_instances = <<~SV
        #{runtime_master_module} #(
          #{runtime_master_parameters}
        ) i_runtime_master (
          .clk_i(#{runtime_clock}), .rst_ni(#{runtime_reset}), .axi(master_#{master_id}_endpoint),
          #{runtime_metric_ports}
          #{protocol_runtime ? '.target_write_burst_count_i(runtime_target_write_bursts),' : ''}
          .done_o(runtime_done), .error_o(runtime_error));
        #{runtime_target_instance}
      SV
      if unauthorized_ahb
        unauthorized_id = unauthorized_ahb.fetch('id')
        runtime_declarations += "\n  logic unauthorized_done, unauthorized_error;"
        runtime_instances += <<~SV
          ocn_tb_ahb_lite_smoke_master #(
            .DeniedAddr(32'h#{format('%08x', management.fetch('base_address'))}),
            .OnlyDenied(1'b1), .Iterations(1)
          ) i_unauthorized_management_master (
            .clk_i(clk), .rst_ni(#{fabric_reset}), .ahb(master_#{unauthorized_id}_endpoint),
            .done_o(unauthorized_done), .error_o(unauthorized_error));
        SV
      end
      runtime_wait = unauthorized_ahb ? 'wait (runtime_done && unauthorized_done);' : 'wait (runtime_done);'
      unauthorized_check = unauthorized_ahb ?
        'if (unauthorized_error) $fatal(1, "unauthorized management access did not return AHB ERROR");' : ''
      performance_marker = if runtime_mode == 'outstanding_read'
                             <<~SV.chomp
                               $display("SOCGEN_TYPED_CHAIN_PERFORMANCE_METRICS target=#{target_id} transactions=#{runtime_iterations} window=#{runtime_window} queue_depth=#{targets.fetch(target_id).fetch('resolved_performance').fetch('queue_depth')} slices=#{targets.fetch(target_id).fetch('resolved_performance').fetch('register_slices')} ingress_cdc_log_depth=#{masters.fetch(master_id).fetch('resolved_performance').fetch('cdc_log_depth')} target_cdc_log_depth=#{targets.fetch(target_id).fetch('resolved_performance').fetch('cdc_log_depth')} target_stall=#{runtime_target_stall} avg_cycles=%0d p99_cycles=%0d max_cycles=%0d max_outstanding=%0d ingress_cdc_hwm=%0d target_cdc_hwm=%0d queue_hwm=%0d burst_length=#{runtime_burst_length} target_bursts=%0d target_beats=%0d last_len=%0d",
                                        runtime_average_latency, runtime_p99_latency, runtime_max_latency,
                                        runtime_max_outstanding, master_cdc_high_water[#{master_index}],
                                        target_cdc_high_water[#{target_index}], target_queue_high_water[#{target_index}],
                                        runtime_target_read_bursts, runtime_target_read_beats,
                                        runtime_target_last_ar_len);
                             SV
                           elsif runtime_mode == 'outstanding_write'
                             <<~SV.chomp
                               $display("SOCGEN_TYPED_CHAIN_WRITE_PERFORMANCE_METRICS target=#{target_id} transactions=#{runtime_iterations} window=#{runtime_window} aw_w_gap=#{runtime_aw_w_gap} b_backpressure=#{runtime_response_backpressure_cycles} queue_depth=#{targets.fetch(target_id).fetch('resolved_performance').fetch('queue_depth')} slices=#{targets.fetch(target_id).fetch('resolved_performance').fetch('register_slices')} ingress_cdc_log_depth=#{masters.fetch(master_id).fetch('resolved_performance').fetch('cdc_log_depth')} target_stall=#{runtime_target_stall} avg_cycles=%0d p99_cycles=%0d max_cycles=%0d max_outstanding=%0d max_aw_ahead=%0d ingress_cdc_hwm=%0d target_cdc_hwm=%0d queue_hwm=%0d burst_length=#{runtime_burst_length} target_bursts=%0d target_beats=%0d last_len=%0d",
                                        runtime_average_latency, runtime_p99_latency, runtime_max_latency,
                                        runtime_max_outstanding, runtime_max_aw_ahead,
                                        master_cdc_high_water[#{master_index}],
                                        target_cdc_high_water[#{target_index}], target_queue_high_water[#{target_index}],
                                        runtime_target_write_bursts, runtime_target_write_beats,
                                        runtime_target_last_aw_len);
                             SV
                           elsif protocol_runtime
                             "$display(\"SOCGEN_TYPED_CHAIN_WRITE_PROTOCOL_PASS target=#{target_id} sanitizer=1 target_writes=%0d target_beats=%0d\", runtime_target_write_bursts, runtime_target_write_beats);"
                           else
                             ''
                           end
      runtime_completion = <<~SV
        #{runtime_wait}
        repeat (8) @(posedge clk);
        if (runtime_error) $fatal(1, "typed generated composition runtime scoreboard failed");
        #{unauthorized_check}
        #{performance_marker}
        #{management_async_runtime ? '$display("SOCGEN_MANAGEMENT_CDC_POR_PASS fabric_half=%0d management_half=%0d phase=%0d por_mode=%0d skew=%0d", fabric_half_period_ns, management_half_period_ns, management_phase_ns, por_mode, por_skew_cycles);' : ''}
        $display("SOCGEN_TYPED_CHAIN_RUNTIME_PASS master=#{master_id} target=#{target_id} address=0x#{format('%08x', address)}");
        $display("SOCGEN_TYPED_CHAIN_SMOKE_PASS masters=#{master_plans.length} targets=#{target_plans.length}");
        $finish;
      SV
    end
    clock_reset_declarations = if management_runtime
                                 <<~SV.chomp
                                   logic clk = 1'b0;
                                   logic management_clk = 1'b0;
                                   logic fabric_rst_n = 1'b0;
                                   logic management_rst_n = 1'b0;
                                   integer fabric_half_period_ns = 5;
                                   integer management_half_period_ns = 7;
                                   integer management_phase_ns = 0;
                                   integer por_mode = 0;
                                   integer por_skew_cycles = 4;
                                   initial begin
                                     void'($value$plusargs("FABRIC_HALF_PERIOD_NS=%d", fabric_half_period_ns));
                                     if (fabric_half_period_ns < 1) $fatal(1, "FABRIC_HALF_PERIOD_NS must be positive");
                                     forever #(fabric_half_period_ns) clk = ~clk;
                                   end
                                   initial begin
                                     void'($value$plusargs("MANAGEMENT_HALF_PERIOD_NS=%d", management_half_period_ns));
                                     void'($value$plusargs("MANAGEMENT_PHASE_NS=%d", management_phase_ns));
                                     if (management_half_period_ns < 1 || management_phase_ns < 0)
                                       $fatal(1, "management clock period/phase is invalid");
                                     #(management_phase_ns);
                                     forever #(management_half_period_ns) management_clk = ~management_clk;
                                   end
                                 SV
                               else
                                 <<~SV.chomp
                                   logic clk = 1'b0;
                                   logic rst_n = 1'b0;
                                   always #5 clk = ~clk;
                                 SV
                               end
    reset_sequence = if management_runtime
                       <<~SV.chomp
                         void'($value$plusargs("POR_MODE=%d", por_mode));
                         void'($value$plusargs("POR_SKEW_CYCLES=%d", por_skew_cycles));
                         if (por_mode < 0 || por_mode > 2 || por_skew_cycles < 0)
                           $fatal(1, "POR_MODE/POR_SKEW_CYCLES is invalid");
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
                       SV
                     else
                       <<~SV.chomp
                         repeat (4) @(posedge clk);
                         rst_n = 1'b1;
                       SV
                     end
    <<~SV
      // Generated typed-chain elaboration smoke. Do not edit.
      module socgen_#{config_name}_typed_chain_smoke;
      #{clock_reset_declarations.lines.map { |line| "  #{line}" }.join}
      #{performance_runtime ? "  logic runtime_source_clk = 1'b0;\n  always #1 runtime_source_clk = ~runtime_source_clk;" : ''}
      #{performance_target_cdc ? "  logic runtime_target_clk = 1'b0;\n  always #7 runtime_target_clk = ~runtime_target_clk;" : ''}
      #{declarations.join("\n")}
      #{runtime_declarations}
        socgen_#{config_name}_typed_fabric_top i_typed_fabric (
          #{top_ports.join(",\n      ")}
        );
      #{runtime_instances}
        initial begin
      #{reset_sequence.lines.map { |line| "    #{line}" }.join}
          #{runtime_completion}
        end
        initial begin
          #(64'd#{runtime_watchdog_ns});
          $fatal(1, "typed generated composition runtime watchdog expired");
        end
      endmodule
    SV
  end

  def island_maps(island, peripherals)
    windows = island.fetch('windows')
    names = island.fetch('peripherals')
    fail_emit("island #{island.fetch('name')} has no global window") if windows.empty?
    fail_emit("island #{island.fetch('name')} has no peripheral") if names.empty?
    fail_emit("island #{island.fetch('name')} peripheral map is incomplete") unless peripherals.length == names.length
    island_rules = windows.map do |window|
      "'{idx: 0, start_addr: 32'h#{format('%08x', window.fetch('start'))}, end_addr: 32'h#{format('%08x', window.fetch('end'))}}"
    end
    local_rules = peripherals.each_with_index.flat_map do |peripheral, index|
      primary = "'{idx: #{index}, start_addr: 32'h#{format('%08x', peripheral.fetch('start'))}, end_addr: 32'h#{format('%08x', peripheral.fetch('end'))}}"
      aliases = peripheral.fetch('aliases', []).map do |alias_entry|
        "'{idx: #{index}, start_addr: 32'h#{format('%08x', alias_entry.fetch('start'))}, end_addr: 32'h#{format('%08x', alias_entry.fetch('end'))}}"
      end
      [primary, *aliases]
    end
    <<~SV.chomp
      typedef axi_pkg::xbar_rule_32_t rule_t;
      localparam rule_t [#{windows.length - 1}:0] IslandMap = '{#{island_rules.join(', ')}};
      localparam rule_t [#{local_rules.length - 1}:0] LocalMap = '{#{local_rules.join(', ')}};
    SV
  end

  def multislave_apb_instance(protocol, stage, source, current_clock, island, peripherals, cdc_log_depth)
    count = island.fetch('peripherals').length
    windows = island.fetch('windows').length
    rules = peripherals.sum { |peripheral| 1 + peripheral.fetch('aliases', []).length }
    module_name = "ocn_axi_lite_#{protocol}_multislave_cdc_island"
    <<~SV.chomp
      #{module_name} #(
        .NumTargets(#{count}), .NumAddrRules(#{rules}), .NumIslandAddrRules(#{windows}),
        .CdcLogDepth(#{cdc_log_depth}), .rule_t(rule_t)
      ) i_stage_#{stage}_#{protocol} (
        .fabric_clk_i(#{clock_signal(current_clock)}), .fabric_rst_ni(#{reset_signal(current_clock)}),
        .axi_lite(#{source}), .periph_clk_i(endpoint_clk_i), .periph_rst_ni(endpoint_rst_ni),
        .counter_clear_i(1'b0), .apb_targets(endpoint_apb),
        .island_addr_map_i(IslandMap), .local_addr_map_i(LocalMap),
        .request_count_o(), .error_count_o(), .local_miss_count_o(), .timeout_count_o());
    SV
  end

  def axi_decl(name, width, id_width)
    "  AXI_BUS #(.AXI_ADDR_WIDTH(32), .AXI_DATA_WIDTH(#{width}), .AXI_ID_WIDTH(#{id_width}), .AXI_USER_WIDTH(1)) #{name} ();"
  end

  def clock_signal(domain)
    domain == 'fabric' ? 'fabric_clk_i' : 'endpoint_clk_i'
  end

  def reset_signal(domain)
    domain == 'fabric' ? 'fabric_rst_ni' : 'endpoint_rst_ni'
  end

  def integer(value, label)
    Integer(value)
  rescue ArgumentError, TypeError
    fail_emit("#{label} must be an integer")
  end

  def fail_emit(message)
    raise Error, message
  end
end
