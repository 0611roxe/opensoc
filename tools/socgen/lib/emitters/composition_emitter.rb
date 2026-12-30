# frozen_string_literal: true

# Emits the mixed-protocol boundary exclusively from Resolved IR.
module SocgenCompositionEmitter
  class Error < StandardError; end

  module_function

  def emit(ir)
    return {} unless ir.fetch("backend") == "composition"

    config_name = ir.fetch("config")
    target_names = ir.fetch("targets").sort_by { |entry| entry.fetch("index") }.map { |entry| entry.fetch("name") }
    master_names = ir.fetch("masters").sort_by { |entry| entry.fetch("index") }.map { |entry| entry.fetch("name") }
    region_data = ir.fetch("regions").sort_by { |entry| entry.fetch("index") }.map do |entry|
      { name: entry.fetch("name"), target: entry.fetch("target"), start: entry.fetch("start"), end: entry.fetch("end") }
    end
    region_by_name = region_data.to_h { |entry| [entry.fetch(:name), entry] }
    hex = ->(value) { format("32'h%08x", Integer(value)) }
    composition_target_index = target_names.each_with_index.to_h
    legacy_target_index = %w[dsram sdram ahb_window apb_sys apb_slow].each_with_index.to_h
    composition_master_index = master_names.each_with_index.to_h
    composition_rules = region_data.reverse.map do |region|
      "'{idx: 32'd#{legacy_target_index.fetch(region[:target])}, start_addr: #{hex.call(region[:start])}, end_addr: #{hex.call(region[:end])}}"
    end.join(",\n      ")
    composition_starts = region_data.reverse.map { |region| hex.call(region[:start]) }.join(', ')
    composition_ends = region_data.reverse.map { |region| hex.call(region[:end]) }.join(', ')
    composition_targets = region_data.reverse.map { |region| "3'd#{legacy_target_index.fetch(region[:target])}" }.join(', ')

    design_top_name = "#{config_name}_design_top.sv"
    design_top = <<~SV
      // Generated shared-composition design boundary. Do not edit.
      module socgen_#{config_name}_design_top #(
        parameter bit UseGenericPlanner = 1'b1
      ) (
        input logic core_clk_i, input logic core_rst_ni, AXI_BUS.Slave core_axi,
        input logic debug_clk_i, input logic debug_rst_ni, AXI_BUS.Slave debug_axi,
        input logic dma_clk_i, input logic dma_rst_ni, OCN_AHB_LITE.Slave dma0_ahb,
        input logic fabric_clk_i, input logic fabric_rst_ni,
        input logic dsram_clk_i, input logic dsram_rst_ni, AXI_BUS.Master dsram_axi,
        input logic sdram_clk_i, input logic sdram_rst_ni, AXI_BUS.Master sdram_axi,
        input logic ahb_target_clk_i, input logic ahb_target_rst_ni, OCN_AHB_LITE.Master ahb_window,
        input logic periph_clk_i, input logic periph_rst_ni,
        APB.Master apb_sys, OCN_APB3.Master apb_slow,
        input logic [ocn_cfg_pkg::OCN_CFG_ADDR_WIDTH-1:0] cfg_awaddr_i,
        input logic cfg_awvalid_i, output logic cfg_awready_o,
        input logic [31:0] cfg_wdata_i, input logic [3:0] cfg_wstrb_i, input logic cfg_wvalid_i,
        output logic cfg_wready_o, output logic [1:0] cfg_bresp_o, output logic cfg_bvalid_o,
        input logic cfg_bready_i,
        input logic [ocn_cfg_pkg::OCN_CFG_ADDR_WIDTH-1:0] cfg_araddr_i,
        input logic cfg_arvalid_i,
        output logic cfg_arready_o, output logic [31:0] cfg_rdata_o, output logic [1:0] cfg_rresp_o,
        output logic cfg_rvalid_o, input logic cfg_rready_i,
        output logic fabric_enable_o, output logic quiesce_o, output logic cfg_apply_pulse_o,
        output logic fabric_idle_o, output logic [3:0][31:0] master_cfg_o,
        output logic [3:0][31:0] decerr_count_o, output logic [1:0] ahb_idle_o,
        output logic [1:0][31:0] ahb_protocol_error_count_o,
        output logic [1:0][31:0] ahb_axi_error_count_o,
        output logic [1:0][31:0] ahb_posted_axi_error_count_o,
        output logic [1:0] ahb_posted_axi_error_sticky_o,
        output logic [1:0][5:0] ahb_posted_write_outstanding_o
      );
        typedef axi_pkg::xbar_rule_32_t rule_t;
        localparam int unsigned NumRegions = #{region_data.length};
        localparam rule_t [NumRegions-1:0] AddrMap = '{
          #{composition_rules}
        };
        localparam logic [NumRegions-1:0][31:0] RegionStart = '{#{composition_starts}};
        localparam logic [NumRegions-1:0][31:0] RegionEnd = '{#{composition_ends}};
        localparam logic [NumRegions-1:0][2:0] RegionTarget = '{#{composition_targets}};
        OCN_AHB_LITE #(.ADDR_WIDTH(32), .DATA_WIDTH(32)) ahb_ingress [1:0] ();
        AXI_BUS #(.AXI_ADDR_WIDTH(32), .AXI_DATA_WIDTH(64), .AXI_ID_WIDTH(7), .AXI_USER_WIDTH(1)) target64 [2:0] ();
        AXI_BUS #(.AXI_ADDR_WIDTH(32), .AXI_DATA_WIDTH(32), .AXI_ID_WIDTH(7), .AXI_USER_WIDTH(1)) target32 [1:0] ();
        AXI_BUS #(.AXI_ADDR_WIDTH(32), .AXI_DATA_WIDTH(32), .AXI_ID_WIDTH(7), .AXI_USER_WIDTH(1)) peripheral32 [1:0] ();
        AXI_BUS #(.AXI_ADDR_WIDTH(32), .AXI_DATA_WIDTH(64), .AXI_ID_WIDTH(5), .AXI_USER_WIDTH(1)) normalized_masters [2:0] ();
        AXI_BUS #(.AXI_ADDR_WIDTH(32), .AXI_DATA_WIDTH(64), .AXI_ID_WIDTH(7), .AXI_USER_WIDTH(1)) normalized_targets [4:0] ();
        AXI_BUS #(.AXI_ADDR_WIDTH(32), .AXI_DATA_WIDTH(64), .AXI_ID_WIDTH(5), .AXI_USER_WIDTH(1)) debug64 ();
        AXI_BUS #(.AXI_ADDR_WIDTH(32), .AXI_DATA_WIDTH(32), .AXI_ID_WIDTH(5), .AXI_USER_WIDTH(1)) dma32 ();
        AXI_BUS #(.AXI_ADDR_WIDTH(32), .AXI_DATA_WIDTH(64), .AXI_ID_WIDTH(5), .AXI_USER_WIDTH(1)) dma64 ();
        AXI_BUS #(.AXI_ADDR_WIDTH(32), .AXI_DATA_WIDTH(64), .AXI_ID_WIDTH(7), .AXI_USER_WIDTH(1)) target_limited64 [3:0] ();
        logic [2:0] generic_master_clk, generic_master_rst_n;
        logic [2:0][31:0] generic_master_cfg, generic_decerr_count;
        AXI_LITE #(.AXI_ADDR_WIDTH(32), .AXI_DATA_WIDTH(32)) sys_lite ();
        AXI_LITE #(.AXI_ADDR_WIDTH(32), .AXI_DATA_WIDTH(32)) slow_lite ();
        OCN_APB3 #(.ADDR_WIDTH(32), .DATA_WIDTH(32)) slow_targets [0:0] ();
        localparam rule_t [0:0] SysMap = '{'{idx: 0, start_addr: #{hex.call(region_by_name.fetch('cru')[:start])}, end_addr: #{hex.call(region_by_name.fetch('cru')[:end])}}};
        localparam rule_t [0:0] SlowMap = '{'{idx: 0, start_addr: #{hex.call(region_by_name.fetch('uart')[:start])}, end_addr: #{hex.call(region_by_name.fetch('uart')[:end])}}};

        assign ahb_ingress[0].haddr = dma0_ahb.haddr;
        assign ahb_ingress[0].htrans = dma0_ahb.htrans;
        assign ahb_ingress[0].hburst = dma0_ahb.hburst;
        assign ahb_ingress[0].hwrite = dma0_ahb.hwrite;
        assign ahb_ingress[0].hsize = dma0_ahb.hsize;
        assign ahb_ingress[0].hprot = dma0_ahb.hprot;
        assign ahb_ingress[0].hwdata = dma0_ahb.hwdata;
        assign dma0_ahb.hready = ahb_ingress[0].hready;
        assign dma0_ahb.hrdata = ahb_ingress[0].hrdata;
        assign dma0_ahb.hresp = ahb_ingress[0].hresp;
        assign ahb_ingress[1].haddr = '0;
        assign ahb_ingress[1].htrans = 2'b00;
        assign ahb_ingress[1].hburst = 3'b000;
        assign ahb_ingress[1].hwrite = 1'b0;
        assign ahb_ingress[1].hsize = 3'd2;
        assign ahb_ingress[1].hprot = 4'b0011;
        assign ahb_ingress[1].hwdata = '0;

        if (!UseGenericPlanner) begin : gen_legacy_composition
        ocn_soc_composition #(
          .CdcLogDepth(2), .EnableTarget0Cdc(1'b0), .Target0CdcLogDepth(2),
          .EnableTarget1(1'b1), .EnableTarget1Cdc(1'b1), .Target1CdcLogDepth(2),
          .EnableTarget2(1'b1), .EnableTarget2Cdc(1'b1), .Target2CdcLogDepth(2),
          .Target0QueueDepth(2), .Target1QueueDepth(2), .Target2QueueDepth(2),
          .PeripheralQueueDepth(2), .NumPeripheralTargets(2),
          .NumPeripheralStats(1), .NumIslandStats(1),
          .EnableHighBwBurstLimit(1'b1), .HighBwBurstLimitMaxLen(8'd127),
          .NumRegions(NumRegions), .rule_t(rule_t)
        ) i_composition (
          .axi64_clk_i(core_clk_i), .axi64_rst_ni(core_rst_ni), .axi64_master(core_axi),
          .axi32_clk_i(debug_clk_i), .axi32_rst_ni(debug_rst_ni), .axi32_master(debug_axi),
          .ahb_clk_i('{dma_clk_i, dma_clk_i}), .ahb_rst_ni('{dma_rst_ni, dma_rst_ni}),
          .ahb_masters(ahb_ingress), .ahb_enable_i(2'b01),
          .ahb_burst_coalesce_enable_i(2'b01), .ahb_counter_clear_i(2'b00),
          .fabric_clk_i, .fabric_rst_ni,
          .target0_clk_i(dsram_clk_i), .target0_rst_ni(dsram_rst_ni),
          .bram64_target(target64[0]),
          .target1_clk_i(sdram_clk_i), .target1_rst_ni(sdram_rst_ni),
          .sdram64_target(target64[1]),
          .target2_clk_i(ahb_target_clk_i), .target2_rst_ni(ahb_target_rst_ni),
          .ethernet64_target(target64[2]),
          .peripheral32_targets(peripheral32),
          .peripheral_target_cdc_enabled_i(2'b11),
          .peripheral_request_count_i('0), .peripheral_error_count_i('0),
          .island_local_miss_count_i('0), .island_timeout_count_i('0),
          .peripheral_counter_clear_toggle_o(), .addr_map_i(AddrMap),
          .region_start_i(RegionStart), .region_end_i(RegionEnd), .region_target_i(RegionTarget),
          .cfg_awaddr_i, .cfg_awvalid_i, .cfg_awready_o, .cfg_wdata_i, .cfg_wstrb_i,
          .cfg_wvalid_i, .cfg_wready_o, .cfg_bresp_o, .cfg_bvalid_o, .cfg_bready_i,
          .cfg_araddr_i, .cfg_arvalid_i, .cfg_arready_o, .cfg_rdata_o, .cfg_rresp_o,
          .cfg_rvalid_o, .cfg_rready_i, .fabric_enable_o, .quiesce_o, .cfg_apply_pulse_o,
          .fabric_idle_o, .master_cfg_o, .decerr_count_o, .ahb_idle_o,
          .ahb_protocol_error_count_o, .ahb_axi_error_count_o,
          .ahb_posted_axi_error_count_o, .ahb_posted_axi_error_sticky_o,
          .ahb_posted_write_outstanding_o
        );
        end else begin : gen_generic_planner
          `AXI_ASSIGN(normalized_masters[#{composition_master_index.fetch('core')}], core_axi)

          ocn_axi_width_upsizer_32_to_64 #(.IdWidth(5)) i_debug_up (
            .clk_i(debug_clk_i), .rst_ni(debug_rst_ni), .axi32(debug_axi), .axi64(debug64));
          `AXI_ASSIGN(normalized_masters[#{composition_master_index.fetch('debug')}], debug64)

          ocn_ahb_lite_to_axi_master #(
            .AddrWidth(32), .DataWidth(32), .IdWidth(5), .SourceId(5'd2),
            .EnableBurstCoalesce(1'b1), .PostedWriteEnable(1'b0)
          ) i_dma_ahb_ingress (
            .clk_i(dma_clk_i), .rst_ni(dma_rst_ni), .enable_i(1'b1),
            .burst_coalesce_enable_i(1'b1), .counter_clear_i(1'b0),
            .ahb(ahb_ingress[0]), .axi(dma32), .idle_o(ahb_idle_o[0]),
            .protocol_error_count_o(ahb_protocol_error_count_o[0]),
            .axi_error_count_o(ahb_axi_error_count_o[0]),
            .posted_axi_error_count_o(ahb_posted_axi_error_count_o[0]),
            .posted_axi_error_sticky_o(ahb_posted_axi_error_sticky_o[0]),
            .posted_write_outstanding_o(ahb_posted_write_outstanding_o[0]));
          ocn_axi_width_upsizer_32_to_64 #(.IdWidth(5)) i_dma_up (
            .clk_i(dma_clk_i), .rst_ni(dma_rst_ni), .axi32(dma32), .axi64(dma64));
          `AXI_ASSIGN(normalized_masters[#{composition_master_index.fetch('dma0')}], dma64)

          assign generic_master_clk[#{composition_master_index.fetch('core')}] = core_clk_i;
          assign generic_master_clk[#{composition_master_index.fetch('debug')}] = debug_clk_i;
          assign generic_master_clk[#{composition_master_index.fetch('dma0')}] = dma_clk_i;
          assign generic_master_rst_n[#{composition_master_index.fetch('core')}] = core_rst_ni;
          assign generic_master_rst_n[#{composition_master_index.fetch('debug')}] = debug_rst_ni;
          assign generic_master_rst_n[#{composition_master_index.fetch('dma0')}] = dma_rst_ni;
          socgen_#{config_name}_fabric_template #(.EnableRuntimeConfig(1'b1)) i_fabric (
            .master_clk_i(generic_master_clk), .master_rst_ni(generic_master_rst_n),
            .normalized_masters, .fabric_clk_i, .fabric_rst_ni, .normalized_targets,
            .cfg_awaddr_i, .cfg_awvalid_i, .cfg_awready_o, .cfg_wdata_i, .cfg_wstrb_i,
            .cfg_wvalid_i, .cfg_wready_o, .cfg_bresp_o, .cfg_bvalid_o, .cfg_bready_i,
            .cfg_araddr_i, .cfg_arvalid_i, .cfg_arready_o, .cfg_rdata_o, .cfg_rresp_o,
            .cfg_rvalid_o, .cfg_rready_i, .fabric_enable_o, .quiesce_o,
            .cfg_apply_pulse_o, .fabric_idle_o, .master_cfg_o(generic_master_cfg),
            .decerr_count_o(generic_decerr_count));
          assign master_cfg_o[0] = generic_master_cfg[#{composition_master_index.fetch('core')}];
          assign master_cfg_o[1] = generic_master_cfg[#{composition_master_index.fetch('debug')}];
          assign master_cfg_o[2] = generic_master_cfg[#{composition_master_index.fetch('dma0')}];
          assign master_cfg_o[3] = '0;
          assign decerr_count_o[0] = generic_decerr_count[#{composition_master_index.fetch('core')}];
          assign decerr_count_o[1] = generic_decerr_count[#{composition_master_index.fetch('debug')}];
          assign decerr_count_o[2] = generic_decerr_count[#{composition_master_index.fetch('dma0')}];
          assign decerr_count_o[3] = '0;
          assign ahb_idle_o[1] = 1'b1;
          assign ahb_protocol_error_count_o[1] = '0;
          assign ahb_axi_error_count_o[1] = '0;
          assign ahb_posted_axi_error_count_o[1] = '0;
          assign ahb_posted_axi_error_sticky_o[1] = 1'b0;
          assign ahb_posted_write_outstanding_o[1] = '0;

          ocn_axi_burst_limit #(.IdWidth(7), .MaxLen(8'd127), .CutPath(1'b1)) i_dsram_limit (
            .clk_i(fabric_clk_i), .rst_ni(fabric_rst_ni),
            .axi_in(normalized_targets[#{composition_target_index.fetch('dsram')}]), .axi_out(target_limited64[0]));
          `AXI_ASSIGN(target64[0], target_limited64[0])

          ocn_axi_ingress_cdc #(.IdWidth(7), .DataWidth(64), .LogDepth(2)) i_sdram_cdc (
            .src_clk_i(fabric_clk_i), .src_rst_ni(fabric_rst_ni), .src_axi(normalized_targets[#{composition_target_index.fetch('sdram')}]),
            .fabric_clk_i(sdram_clk_i), .fabric_rst_ni(sdram_rst_ni), .fabric_axi(target64[1]));

          ocn_axi_burst_limit #(.IdWidth(7), .MaxLen(8'd127), .CutPath(1'b1)) i_ahb_limit (
            .clk_i(fabric_clk_i), .rst_ni(fabric_rst_ni),
            .axi_in(normalized_targets[#{composition_target_index.fetch('ahb_window')}]), .axi_out(target_limited64[1]));
          ocn_axi_ingress_cdc #(.IdWidth(7), .DataWidth(64), .LogDepth(2)) i_ahb_target_cdc (
            .src_clk_i(fabric_clk_i), .src_rst_ni(fabric_rst_ni), .src_axi(target_limited64[1]),
            .fabric_clk_i(ahb_target_clk_i), .fabric_rst_ni(ahb_target_rst_ni),
            .fabric_axi(target64[2]));

          ocn_axi_burst_limit #(.IdWidth(7), .MaxLen(8'd127), .CutPath(1'b1)) i_sys_limit (
            .clk_i(fabric_clk_i), .rst_ni(fabric_rst_ni),
            .axi_in(normalized_targets[#{composition_target_index.fetch('apb_sys')}]), .axi_out(target_limited64[2]));
          ocn_axi_width_downsizer_64_to_32 #(.IdWidth(7)) i_sys_down (
            .clk_i(fabric_clk_i), .rst_ni(fabric_rst_ni),
            .axi64(target_limited64[2]), .axi32(peripheral32[0]));

          ocn_axi_burst_limit #(.IdWidth(7), .MaxLen(8'd127), .CutPath(1'b1)) i_slow_limit (
            .clk_i(fabric_clk_i), .rst_ni(fabric_rst_ni),
            .axi_in(normalized_targets[#{composition_target_index.fetch('apb_slow')}]), .axi_out(target_limited64[3]));
          ocn_axi_width_downsizer_64_to_32 #(.IdWidth(7)) i_slow_down (
            .clk_i(fabric_clk_i), .rst_ni(fabric_rst_ni),
            .axi64(target_limited64[3]), .axi32(peripheral32[1]));
        end

        ocn_axi_width_downsizer_64_to_32 #(.IdWidth(7)) i_dsram_down (
          .clk_i(dsram_clk_i), .rst_ni(dsram_rst_ni), .axi64(target64[0]), .axi32(target32[0]));
        ocn_axi_id_width_adapter #(.InIdWidth(7), .OutIdWidth(8), .DataWidth(32)) i_dsram_id (
          .axi_in(target32[0]), .axi_out(dsram_axi));
        ocn_axi_id_width_adapter #(.InIdWidth(7), .OutIdWidth(8), .DataWidth(64)) i_sdram_id (
          .axi_in(target64[1]), .axi_out(sdram_axi));
        ocn_axi_width_downsizer_64_to_32 #(.IdWidth(7)) i_ahb_down (
          .clk_i(ahb_target_clk_i), .rst_ni(ahb_target_rst_ni), .axi64(target64[2]), .axi32(target32[1]));
        ocn_axi_to_ahb_lite #(.DataWidth(32), .IdWidth(7)) i_ahb_bridge (
          .clk_i(ahb_target_clk_i), .rst_ni(ahb_target_rst_ni), .axi(target32[1]), .ahb(ahb_window));
        ocn_axi_to_axi_lite_single #(
          .IdWidth(7), .EnforceBurstRange(1'b1),
          .TargetStartAddr(#{hex.call(region_by_name.fetch('cru')[:start])}),
          .TargetEndAddr(#{hex.call(region_by_name.fetch('cru')[:end])})
        ) i_sys_split (.clk_i(fabric_clk_i), .rst_ni(fabric_rst_ni), .axi(peripheral32[0]), .axi_lite(sys_lite));
        ocn_axi_lite_apb4_cdc_island #(.CdcLogDepth(2), .rule_t(rule_t)) i_sys_cdc (
          .fabric_clk_i, .fabric_rst_ni, .axi_lite(sys_lite), .periph_clk_i, .periph_rst_ni,
          .apb_target(apb_sys), .addr_map_i(SysMap));
        ocn_axi_to_axi_lite_single #(
          .IdWidth(7), .EnforceBurstRange(1'b1),
          .TargetStartAddr(#{hex.call(region_by_name.fetch('uart')[:start])}),
          .TargetEndAddr(#{hex.call(region_by_name.fetch('uart')[:end])})
        ) i_slow_split (.clk_i(fabric_clk_i), .rst_ni(fabric_rst_ni), .axi(peripheral32[1]), .axi_lite(slow_lite));
        ocn_axi_lite_apb3_multislave_cdc_island #(
          .NumTargets(1), .NumAddrRules(1), .CdcLogDepth(2), .rule_t(rule_t)
        ) i_slow_cdc (
          .fabric_clk_i, .fabric_rst_ni, .axi_lite(slow_lite), .periph_clk_i, .periph_rst_ni,
          .counter_clear_i(1'b0), .apb_targets(slow_targets), .island_addr_map_i(SlowMap),
          .local_addr_map_i(SlowMap), .request_count_o(), .error_count_o(),
          .local_miss_count_o(), .timeout_count_o());
        assign apb_slow.paddr = slow_targets[0].paddr;
        assign apb_slow.psel = slow_targets[0].psel;
        assign apb_slow.penable = slow_targets[0].penable;
        assign apb_slow.pwrite = slow_targets[0].pwrite;
        assign apb_slow.pwdata = slow_targets[0].pwdata;
        assign slow_targets[0].prdata = apb_slow.prdata;
        assign slow_targets[0].pready = apb_slow.pready;
        assign slow_targets[0].pslverr = apb_slow.pslverr;
        initial $display("SOCGEN_COMPOSITION_DESIGN_TOP_PASS planner=%s masters=3 targets=5 regions=#{region_data.length} chains=axi32+axi64cdc+ahb32+apb4cdc+apb3cdc data=64 id=5/7/8",
                         UseGenericPlanner ? "generic" : "legacy");
      endmodule
    SV
    { design_top_name => design_top, :file_names => [design_top_name],
      :design_top_name => design_top_name }
  rescue KeyError => error
    raise Error, "resolved IR missing #{error.key}"
  end
end
