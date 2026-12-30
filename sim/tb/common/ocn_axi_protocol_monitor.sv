// Simulation monitor for the AXI valid/ready stability rule. It is intentionally
// project-owned so it checks the AXI interface independently of VIP checks.
module ocn_axi_protocol_monitor (
  input logic clk_i,
  input logic rst_ni,
  AXI_BUS.Monitor axi
);
  logic aw_hold_q, w_hold_q, b_hold_q, ar_hold_q, r_hold_q;
  logic [$bits({axi.aw_id, axi.aw_addr, axi.aw_len, axi.aw_size, axi.aw_burst,
               axi.aw_lock, axi.aw_cache, axi.aw_prot, axi.aw_qos, axi.aw_region,
               axi.aw_atop, axi.aw_user})-1:0] aw_payload_q;
  logic [$bits({axi.w_data, axi.w_strb, axi.w_last, axi.w_user})-1:0] w_payload_q;
  logic [$bits({axi.b_id, axi.b_resp, axi.b_user})-1:0] b_payload_q;
  logic [$bits({axi.ar_id, axi.ar_addr, axi.ar_len, axi.ar_size, axi.ar_burst,
               axi.ar_lock, axi.ar_cache, axi.ar_prot, axi.ar_qos, axi.ar_region,
               axi.ar_user})-1:0] ar_payload_q;
  logic [$bits({axi.r_id, axi.r_data, axi.r_resp, axi.r_last, axi.r_user})-1:0] r_payload_q;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      aw_hold_q <= 1'b0; w_hold_q <= 1'b0; b_hold_q <= 1'b0;
      ar_hold_q <= 1'b0; r_hold_q <= 1'b0;
      aw_payload_q <= '0; w_payload_q <= '0; b_payload_q <= '0;
      ar_payload_q <= '0; r_payload_q <= '0;
    end else begin
      if (axi.aw_valid && !axi.aw_ready) begin
        if (aw_hold_q && aw_payload_q !== {axi.aw_id, axi.aw_addr, axi.aw_len, axi.aw_size,
                                            axi.aw_burst, axi.aw_lock, axi.aw_cache, axi.aw_prot,
                                            axi.aw_qos, axi.aw_region, axi.aw_atop, axi.aw_user})
          $fatal(1, "AXI AW payload changed while stalled");
        aw_hold_q <= 1'b1;
        aw_payload_q <= {axi.aw_id, axi.aw_addr, axi.aw_len, axi.aw_size, axi.aw_burst,
                         axi.aw_lock, axi.aw_cache, axi.aw_prot, axi.aw_qos, axi.aw_region,
                         axi.aw_atop, axi.aw_user};
      end else aw_hold_q <= 1'b0;
      if (axi.w_valid && !axi.w_ready) begin
        if (w_hold_q && w_payload_q !== {axi.w_data, axi.w_strb, axi.w_last, axi.w_user})
          $fatal(1, "AXI W payload changed while stalled");
        w_hold_q <= 1'b1;
        w_payload_q <= {axi.w_data, axi.w_strb, axi.w_last, axi.w_user};
      end else w_hold_q <= 1'b0;
      if (axi.b_valid && !axi.b_ready) begin
        if (b_hold_q && b_payload_q !== {axi.b_id, axi.b_resp, axi.b_user})
          $fatal(1, "AXI B payload changed while stalled");
        b_hold_q <= 1'b1;
        b_payload_q <= {axi.b_id, axi.b_resp, axi.b_user};
      end else b_hold_q <= 1'b0;
      if (axi.ar_valid && !axi.ar_ready) begin
        if (ar_hold_q && ar_payload_q !== {axi.ar_id, axi.ar_addr, axi.ar_len, axi.ar_size,
                                            axi.ar_burst, axi.ar_lock, axi.ar_cache, axi.ar_prot,
                                            axi.ar_qos, axi.ar_region, axi.ar_user})
          $fatal(1, "AXI AR payload changed while stalled");
        ar_hold_q <= 1'b1;
        ar_payload_q <= {axi.ar_id, axi.ar_addr, axi.ar_len, axi.ar_size, axi.ar_burst,
                         axi.ar_lock, axi.ar_cache, axi.ar_prot, axi.ar_qos, axi.ar_region,
                         axi.ar_user};
      end else ar_hold_q <= 1'b0;
      if (axi.r_valid && !axi.r_ready) begin
        if (r_hold_q && r_payload_q !== {axi.r_id, axi.r_data, axi.r_resp, axi.r_last, axi.r_user})
          $fatal(1, "AXI R payload changed while stalled");
        r_hold_q <= 1'b1;
        r_payload_q <= {axi.r_id, axi.r_data, axi.r_resp, axi.r_last, axi.r_user};
      end else r_hold_q <= 1'b0;
    end
  end
endmodule
