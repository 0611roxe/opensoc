// Adapts a full AXI interface between two static ID widths.  It is intended
// for target ports whose physical ID width differs from the shared-fabric ID.
// Widening zero-extends request IDs and requires the added response bits to be
// zero; narrowing is deliberately rejected because it needs a stateful remap.
module ocn_axi_id_width_adapter #(
  parameter int unsigned InIdWidth = 7,
  parameter int unsigned OutIdWidth = 8,
  parameter int unsigned AddrWidth = 32,
  parameter int unsigned DataWidth = 32,
  parameter int unsigned UserWidth = 1
) (
  AXI_BUS.Slave axi_in,
  AXI_BUS.Master axi_out
);
  initial begin
    if (OutIdWidth < InIdWidth)
      $fatal(1, "ocn_axi_id_width_adapter only supports ID widening");
  end

  generate
    if (OutIdWidth >= InIdWidth) begin : gen_widen
      assign axi_out.aw_id = {{(OutIdWidth - InIdWidth){1'b0}}, axi_in.aw_id};
      assign axi_out.ar_id = {{(OutIdWidth - InIdWidth){1'b0}}, axi_in.ar_id};
    end else begin : gen_unsupported_narrow
      // Keep the module elaboratable for diagnostics; the initial check above
      // terminates simulation before a narrowing connection can be used.
      assign axi_out.aw_id = axi_in.aw_id[OutIdWidth-1:0];
      assign axi_out.ar_id = axi_in.ar_id[OutIdWidth-1:0];
    end
  endgenerate

  assign axi_out.aw_addr = axi_in.aw_addr;
  assign axi_out.aw_len = axi_in.aw_len;
  assign axi_out.aw_size = axi_in.aw_size;
  assign axi_out.aw_burst = axi_in.aw_burst;
  assign axi_out.aw_lock = axi_in.aw_lock;
  assign axi_out.aw_cache = axi_in.aw_cache;
  assign axi_out.aw_prot = axi_in.aw_prot;
  assign axi_out.aw_qos = axi_in.aw_qos;
  assign axi_out.aw_region = axi_in.aw_region;
  assign axi_out.aw_atop = axi_in.aw_atop;
  assign axi_out.aw_user = axi_in.aw_user;
  assign axi_out.aw_valid = axi_in.aw_valid;
  assign axi_in.aw_ready = axi_out.aw_ready;

  assign axi_out.w_data = axi_in.w_data;
  assign axi_out.w_strb = axi_in.w_strb;
  assign axi_out.w_last = axi_in.w_last;
  assign axi_out.w_user = axi_in.w_user;
  assign axi_out.w_valid = axi_in.w_valid;
  assign axi_in.w_ready = axi_out.w_ready;

  assign axi_in.b_id = axi_out.b_id[InIdWidth-1:0];
  assign axi_in.b_resp = axi_out.b_resp;
  assign axi_in.b_user = axi_out.b_user;
  assign axi_in.b_valid = axi_out.b_valid;
  assign axi_out.b_ready = axi_in.b_ready;

  assign axi_out.ar_addr = axi_in.ar_addr;
  assign axi_out.ar_len = axi_in.ar_len;
  assign axi_out.ar_size = axi_in.ar_size;
  assign axi_out.ar_burst = axi_in.ar_burst;
  assign axi_out.ar_lock = axi_in.ar_lock;
  assign axi_out.ar_cache = axi_in.ar_cache;
  assign axi_out.ar_prot = axi_in.ar_prot;
  assign axi_out.ar_qos = axi_in.ar_qos;
  assign axi_out.ar_region = axi_in.ar_region;
  assign axi_out.ar_user = axi_in.ar_user;
  assign axi_out.ar_valid = axi_in.ar_valid;
  assign axi_in.ar_ready = axi_out.ar_ready;

  assign axi_in.r_id = axi_out.r_id[InIdWidth-1:0];
  assign axi_in.r_data = axi_out.r_data;
  assign axi_in.r_resp = axi_out.r_resp;
  assign axi_in.r_last = axi_out.r_last;
  assign axi_in.r_user = axi_out.r_user;
  assign axi_in.r_valid = axi_out.r_valid;
  assign axi_out.r_ready = axi_in.r_ready;

`ifndef SYNTHESIS
`ifndef OCN_ALLOW_BAD_ID
  if (OutIdWidth > InIdWidth) begin : gen_response_id_check
    always_comb begin
      if (axi_out.b_valid) assert (axi_out.b_id[OutIdWidth-1:InIdWidth] == '0);
      if (axi_out.r_valid) assert (axi_out.r_id[OutIdWidth-1:InIdWidth] == '0);
    end
  end
`endif
`endif
endmodule
