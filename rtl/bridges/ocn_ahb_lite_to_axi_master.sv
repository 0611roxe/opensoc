// Interface wrapper for the AHB-Lite ingress core.
module ocn_ahb_lite_to_axi_master #(
  parameter int unsigned AddrWidth = 32,
  parameter int unsigned DataWidth = 32,
  parameter int unsigned IdWidth = 4,
  parameter int unsigned UserWidth = 1,
  parameter logic [IdWidth-1:0] SourceId = '0,
  parameter bit EnableBurstCoalesce = 1'b1,
  parameter bit DefaultNonSecure = 1'b1,
  // Default is strict AHB-Lite error preservation.  The optional posted
  // profile retires writes after local FIFO capture and reports AXI B errors
  // through the dedicated status outputs below.
  parameter bit PostedWriteEnable = 1'b0,
  parameter int unsigned PostedCommandDepth = 4
) (
  input logic clk_i,
  input logic rst_ni,
  input logic enable_i,
  input logic burst_coalesce_enable_i,
  input logic counter_clear_i,
  OCN_AHB_LITE.Slave ahb,
  AXI_BUS.Master axi,
  output logic idle_o,
  output logic [31:0] protocol_error_count_o,
  output logic [31:0] axi_error_count_o,
  output logic [31:0] posted_axi_error_count_o,
  output logic posted_axi_error_sticky_o,
  output logic [IdWidth:0] posted_write_outstanding_o
);
  generate
    if (PostedWriteEnable) begin : gen_posted_write
      ocn_ahb_lite_to_axi_posted_write_core #(
        .AddrWidth(AddrWidth), .DataWidth(DataWidth), .IdWidth(IdWidth),
        .CommandDepth(PostedCommandDepth), .ReadId(SourceId), .DefaultNonSecure(DefaultNonSecure)
      ) i_core (
        .clk_i, .rst_ni, .enable_i, .counter_clear_i,
        .haddr_i(ahb.haddr), .htrans_i(ahb.htrans), .hburst_i(ahb.hburst),
        .hwrite_i(ahb.hwrite), .hsize_i(ahb.hsize), .hprot_i(ahb.hprot),
        .hwdata_i(ahb.hwdata), .hready_o(ahb.hready), .hrdata_o(ahb.hrdata),
        .hresp_o(ahb.hresp),
        .aw_id_o(axi.aw_id), .aw_addr_o(axi.aw_addr), .aw_len_o(axi.aw_len),
        .aw_size_o(axi.aw_size), .aw_burst_o(axi.aw_burst), .aw_lock_o(axi.aw_lock),
        .aw_cache_o(axi.aw_cache), .aw_prot_o(axi.aw_prot), .aw_valid_o(axi.aw_valid),
        .aw_ready_i(axi.aw_ready), .w_data_o(axi.w_data), .w_strb_o(axi.w_strb),
        .w_last_o(axi.w_last), .w_valid_o(axi.w_valid), .w_ready_i(axi.w_ready),
        .b_id_i(axi.b_id), .b_resp_i(axi.b_resp), .b_valid_i(axi.b_valid),
        .b_ready_o(axi.b_ready), .ar_id_o(axi.ar_id), .ar_addr_o(axi.ar_addr),
        .ar_len_o(axi.ar_len), .ar_size_o(axi.ar_size), .ar_burst_o(axi.ar_burst),
        .ar_lock_o(axi.ar_lock), .ar_cache_o(axi.ar_cache), .ar_prot_o(axi.ar_prot),
        .ar_valid_o(axi.ar_valid), .ar_ready_i(axi.ar_ready), .r_id_i(axi.r_id),
        .r_data_i(axi.r_data), .r_resp_i(axi.r_resp), .r_last_i(axi.r_last),
        .r_valid_i(axi.r_valid), .r_ready_o(axi.r_ready), .idle_o,
        .protocol_error_count_o, .axi_error_count_o, .posted_axi_error_count_o,
        .posted_axi_error_sticky_o, .write_outstanding_o(posted_write_outstanding_o),
        .command_level_o()
      );
    end else begin : gen_strict
      ocn_ahb_lite_to_axi_master_core #(
        .AddrWidth(AddrWidth), .DataWidth(DataWidth), .IdWidth(IdWidth), .SourceId(SourceId),
        .EnableBurstCoalesce(EnableBurstCoalesce), .DefaultNonSecure(DefaultNonSecure)
      ) i_core (
        .clk_i, .rst_ni, .enable_i, .burst_coalesce_enable_i, .counter_clear_i,
        .haddr_i(ahb.haddr), .htrans_i(ahb.htrans), .hburst_i(ahb.hburst),
        .hwrite_i(ahb.hwrite), .hsize_i(ahb.hsize), .hprot_i(ahb.hprot),
        .hwdata_i(ahb.hwdata), .hready_o(ahb.hready), .hrdata_o(ahb.hrdata),
        .hresp_o(ahb.hresp),
        .aw_id_o(axi.aw_id), .aw_addr_o(axi.aw_addr), .aw_len_o(axi.aw_len),
        .aw_size_o(axi.aw_size), .aw_burst_o(axi.aw_burst), .aw_lock_o(axi.aw_lock),
        .aw_cache_o(axi.aw_cache), .aw_prot_o(axi.aw_prot), .aw_valid_o(axi.aw_valid),
        .aw_ready_i(axi.aw_ready), .w_data_o(axi.w_data), .w_strb_o(axi.w_strb),
        .w_last_o(axi.w_last), .w_valid_o(axi.w_valid), .w_ready_i(axi.w_ready),
        .b_id_i(axi.b_id), .b_resp_i(axi.b_resp), .b_valid_i(axi.b_valid),
        .b_ready_o(axi.b_ready), .ar_id_o(axi.ar_id), .ar_addr_o(axi.ar_addr),
        .ar_len_o(axi.ar_len), .ar_size_o(axi.ar_size), .ar_burst_o(axi.ar_burst),
        .ar_lock_o(axi.ar_lock), .ar_cache_o(axi.ar_cache), .ar_prot_o(axi.ar_prot),
        .ar_valid_o(axi.ar_valid), .ar_ready_i(axi.ar_ready), .r_id_i(axi.r_id),
        .r_data_i(axi.r_data), .r_resp_i(axi.r_resp), .r_last_i(axi.r_last),
        .r_valid_i(axi.r_valid), .r_ready_o(axi.r_ready), .idle_o,
        .protocol_error_count_o, .axi_error_count_o
      );
      assign posted_axi_error_count_o = '0;
      assign posted_axi_error_sticky_o = 1'b0;
      assign posted_write_outstanding_o = '0;
    end
  endgenerate
  assign axi.aw_atop = '0;
  assign axi.aw_qos = '0;
  assign axi.aw_region = '0;
  assign axi.aw_user = '0;
  assign axi.w_user = '0;
  assign axi.ar_qos = '0;
  assign axi.ar_region = '0;
  assign axi.ar_user = '0;
endmodule
