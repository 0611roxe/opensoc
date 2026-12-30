// Interface wrapper for the scalar AXI-to-AHB-Lite control core.
module ocn_axi_to_ahb_lite #(
  parameter int unsigned AddrWidth = 32,
  parameter int unsigned DataWidth = 32,
  parameter int unsigned IdWidth = 4,
  parameter int unsigned UserWidth = 1
) (
  input logic clk_i,
  input logic rst_ni,
  AXI_BUS.Slave axi,
  OCN_AHB_LITE.Master ahb
);
  ocn_axi_to_ahb_lite_buffered_core #(
    .AddrWidth(AddrWidth), .DataWidth(DataWidth), .IdWidth(IdWidth)
  ) i_core (
    .clk_i, .rst_ni,
    .aw_id_i(axi.aw_id), .aw_addr_i(axi.aw_addr), .aw_len_i(axi.aw_len),
    .aw_size_i(axi.aw_size), .aw_burst_i(axi.aw_burst), .aw_atop_i(axi.aw_atop),
    .aw_valid_i(axi.aw_valid),
    .aw_ready_o(axi.aw_ready), .w_data_i(axi.w_data), .w_strb_i(axi.w_strb),
    .w_last_i(axi.w_last), .w_valid_i(axi.w_valid), .w_ready_o(axi.w_ready),
    .b_id_o(axi.b_id), .b_resp_o(axi.b_resp), .b_valid_o(axi.b_valid),
    .b_ready_i(axi.b_ready), .ar_id_i(axi.ar_id), .ar_addr_i(axi.ar_addr),
    .ar_len_i(axi.ar_len), .ar_size_i(axi.ar_size), .ar_burst_i(axi.ar_burst),
    .ar_valid_i(axi.ar_valid), .ar_ready_o(axi.ar_ready), .r_id_o(axi.r_id),
    .r_data_o(axi.r_data), .r_resp_o(axi.r_resp), .r_last_o(axi.r_last),
    .r_valid_o(axi.r_valid), .r_ready_i(axi.r_ready), .haddr_o(ahb.haddr),
    .htrans_o(ahb.htrans), .hburst_o(ahb.hburst), .hwrite_o(ahb.hwrite),
    .hsize_o(ahb.hsize), .hwdata_o(ahb.hwdata), .hready_i(ahb.hready),
    .hrdata_i(ahb.hrdata), .hresp_i(ahb.hresp)
  );
  assign axi.b_user = '0;
  assign axi.r_user = '0;
endmodule
