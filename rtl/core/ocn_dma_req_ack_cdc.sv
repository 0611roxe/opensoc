// Lossless peripheral-DMA request/acknowledge crossing.  The source holds a
// request until an acknowledge edge returns from the DMA controller.
module ocn_dma_req_ack_cdc (
  input  logic src_clk_i,
  input  logic src_rst_ni,
  input  logic req_src_i,
  input  logic single_src_i,
  output logic ack_src_o,
  input  logic dst_clk_i,
  input  logic dst_rst_ni,
  output logic req_dst_o,
  output logic single_dst_o,
  input  logic ack_dst_i
);
  logic req_hold_src_q, single_hold_src_q;
  logic req_dst_meta_q, req_dst_sync_q;
  logic single_dst_meta_q, single_dst_sync_q;
  logic ack_dst_d_q, req_served_dst_q, ack_toggle_dst_q;
  logic ack_src_meta_q, ack_src_sync_q, ack_src_sync_d_q;
  logic ack_pulse_src;

  assign ack_pulse_src = ack_src_sync_q ^ ack_src_sync_d_q;

  always_ff @(posedge src_clk_i or negedge src_rst_ni) begin
    if (!src_rst_ni) begin
      req_hold_src_q <= 1'b0;
      single_hold_src_q <= 1'b0;
      ack_src_meta_q <= 1'b0;
      ack_src_sync_q <= 1'b0;
      ack_src_sync_d_q <= 1'b0;
    end else begin
      req_hold_src_q <= (req_hold_src_q | req_src_i | single_src_i) & ~ack_pulse_src;
      single_hold_src_q <= (single_hold_src_q | single_src_i) & ~ack_pulse_src;
      ack_src_meta_q <= ack_toggle_dst_q;
      ack_src_sync_q <= ack_src_meta_q;
      ack_src_sync_d_q <= ack_src_sync_q;
    end
  end

  always_ff @(posedge dst_clk_i or negedge dst_rst_ni) begin
    if (!dst_rst_ni) begin
      req_dst_meta_q <= 1'b0;
      req_dst_sync_q <= 1'b0;
      single_dst_meta_q <= 1'b0;
      single_dst_sync_q <= 1'b0;
      ack_dst_d_q <= 1'b0;
      req_served_dst_q <= 1'b0;
      ack_toggle_dst_q <= 1'b0;
    end else begin
      req_dst_meta_q <= req_hold_src_q;
      req_dst_sync_q <= req_dst_meta_q;
      single_dst_meta_q <= single_hold_src_q;
      single_dst_sync_q <= single_dst_meta_q;
      ack_dst_d_q <= ack_dst_i;
      req_served_dst_q <= (req_served_dst_q | (ack_dst_i & ~ack_dst_d_q)) & req_dst_sync_q;
      ack_toggle_dst_q <= ack_toggle_dst_q ^ (ack_dst_i & ~ack_dst_d_q);
    end
  end

  assign req_dst_o = req_dst_sync_q & ~req_served_dst_q;
  assign single_dst_o = single_dst_sync_q & req_dst_sync_q & ~req_served_dst_q;
  assign ack_src_o = ack_pulse_src;
endmodule
