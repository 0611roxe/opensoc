// Software-controlled admission gate for a non-real-time source.  It blocks
// new AW/AR handshakes while preserving W and all response channels for work
// that was already accepted before the QoS policy changed.
module ocn_axi_command_gate (
  input logic gate_i,
  AXI_BUS.Slave axi_in,
  AXI_BUS.Master axi_out
);
  always_comb begin
    axi_out.aw_id = axi_in.aw_id; axi_out.aw_addr = axi_in.aw_addr; axi_out.aw_len = axi_in.aw_len;
    axi_out.aw_size = axi_in.aw_size; axi_out.aw_burst = axi_in.aw_burst; axi_out.aw_lock = axi_in.aw_lock;
    axi_out.aw_cache = axi_in.aw_cache; axi_out.aw_prot = axi_in.aw_prot; axi_out.aw_qos = axi_in.aw_qos;
    axi_out.aw_region = axi_in.aw_region; axi_out.aw_atop = axi_in.aw_atop; axi_out.aw_user = axi_in.aw_user;
    axi_out.aw_valid = axi_in.aw_valid && !gate_i; axi_in.aw_ready = axi_out.aw_ready && !gate_i;
    axi_out.w_data = axi_in.w_data; axi_out.w_strb = axi_in.w_strb; axi_out.w_last = axi_in.w_last;
    axi_out.w_user = axi_in.w_user; axi_out.w_valid = axi_in.w_valid; axi_in.w_ready = axi_out.w_ready;
    axi_in.b_id = axi_out.b_id; axi_in.b_resp = axi_out.b_resp; axi_in.b_user = axi_out.b_user;
    axi_in.b_valid = axi_out.b_valid; axi_out.b_ready = axi_in.b_ready;
    axi_out.ar_id = axi_in.ar_id; axi_out.ar_addr = axi_in.ar_addr; axi_out.ar_len = axi_in.ar_len;
    axi_out.ar_size = axi_in.ar_size; axi_out.ar_burst = axi_in.ar_burst; axi_out.ar_lock = axi_in.ar_lock;
    axi_out.ar_cache = axi_in.ar_cache; axi_out.ar_prot = axi_in.ar_prot; axi_out.ar_qos = axi_in.ar_qos;
    axi_out.ar_region = axi_in.ar_region; axi_out.ar_user = axi_in.ar_user;
    axi_out.ar_valid = axi_in.ar_valid && !gate_i; axi_in.ar_ready = axi_out.ar_ready && !gate_i;
    axi_in.r_id = axi_out.r_id; axi_in.r_data = axi_out.r_data; axi_in.r_resp = axi_out.r_resp;
    axi_in.r_last = axi_out.r_last; axi_in.r_user = axi_out.r_user; axi_in.r_valid = axi_out.r_valid;
    axi_out.r_ready = axi_in.r_ready;
  end
endmodule
