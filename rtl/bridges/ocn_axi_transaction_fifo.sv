// Bounded AXI transaction queue used around single-active protocol adapters.
// It keeps AW/W/AR and B/R channels independently buffered, so an upstream
// source can submit a bounded number of requests while the adapter retires a
// preceding conversion.  AXI IDs and response codes pass through unchanged.
module ocn_axi_transaction_fifo #(
  parameter int unsigned AddrWidth = 32,
  parameter int unsigned DataWidth = 64,
  parameter int unsigned IdWidth = 7,
  parameter int unsigned UserWidth = 1,
  parameter int unsigned Depth = 4
) (
  input logic clk_i,
  input logic rst_ni,
  AXI_BUS.Slave axi_in,
  AXI_BUS.Master axi_out,
  output logic [31:0] command_high_water_o
);
  axi_fifo_intf #(
    .ADDR_WIDTH(AddrWidth), .DATA_WIDTH(DataWidth), .ID_WIDTH(IdWidth),
    .USER_WIDTH(UserWidth), .DEPTH(Depth), .FALL_THROUGH(0)
  ) i_fifo (
    .clk_i, .rst_ni, .test_i(1'b0), .slv(axi_in), .mst(axi_out)
  );

  // This is an interface-level command occupancy rather than a probe into
  // axi_fifo internals: accepted AW/AR commands that have not crossed the
  // FIFO output boundary.  It remains valid if the implementation changes.
  logic [31:0] write_level_q, read_level_q;
  logic [31:0] command_level;
  logic aw_in_fire, aw_out_fire, ar_in_fire, ar_out_fire;
  assign aw_in_fire = axi_in.aw_valid && axi_in.aw_ready;
  assign aw_out_fire = axi_out.aw_valid && axi_out.aw_ready;
  assign ar_in_fire = axi_in.ar_valid && axi_in.ar_ready;
  assign ar_out_fire = axi_out.ar_valid && axi_out.ar_ready;
  assign command_level = write_level_q + read_level_q;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      write_level_q <= '0;
      read_level_q <= '0;
      command_high_water_o <= '0;
    end else begin
      case ({aw_in_fire, aw_out_fire})
        2'b10: write_level_q <= write_level_q + 32'd1;
        2'b01: write_level_q <= write_level_q - 32'd1;
        default: ;
      endcase
      case ({ar_in_fire, ar_out_fire})
        2'b10: read_level_q <= read_level_q + 32'd1;
        2'b01: read_level_q <= read_level_q - 32'd1;
        default: ;
      endcase
      if (command_level > command_high_water_o)
        command_high_water_o <= command_level;
    end
  end

`ifndef SYNTHESIS
  // The underlying PULP FIFO owns channel storage.  These boundary checks
  // prove the contract relied on by the single-active APB/AHB adapters:
  // every source response has a preceding request and reset cannot emit a
  // stale response after dropping queued work.
  // In-flight transactions may already have left this FIFO and be waiting in
  // downstream adapters or the target.  They are therefore not bounded by
  // Depth.  Keep wide accounting counters for response-underflow checks and
  // constrain only the boundary occupancy above.
  logic [31:0] write_inflight_q, read_inflight_q;
  logic aw_fire, b_fire, ar_fire, r_last_fire;

  assign aw_fire = axi_in.aw_valid && axi_in.aw_ready;
  assign b_fire = axi_in.b_valid && axi_in.b_ready;
  assign ar_fire = axi_in.ar_valid && axi_in.ar_ready;
  assign r_last_fire = axi_in.r_valid && axi_in.r_ready && axi_in.r_last;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      write_inflight_q <= '0;
      read_inflight_q <= '0;
    end else begin
      unique case ({aw_fire, b_fire})
        2'b10: write_inflight_q <= write_inflight_q + 1'b1;
        2'b01: write_inflight_q <= write_inflight_q - 1'b1;
        default: ;
      endcase
      unique case ({ar_fire, r_last_fire})
        2'b10: read_inflight_q <= read_inflight_q + 1'b1;
        2'b01: read_inflight_q <= read_inflight_q - 1'b1;
        default: ;
      endcase
    end
  end

  property p_b_has_request;
    @(posedge clk_i) disable iff (!rst_ni)
      b_fire |-> (write_inflight_q != 0 || aw_fire);
  endproperty
  assert property (p_b_has_request);

  property p_r_last_has_request;
    @(posedge clk_i) disable iff (!rst_ni)
      r_last_fire |-> (read_inflight_q != 0 || ar_fire);
  endproperty
  assert property (p_r_last_has_request);

  property p_write_queue_depth_bounded;
    @(posedge clk_i) disable iff (!rst_ni)
      write_level_q <= 32'(Depth);
  endproperty
  assert property (p_write_queue_depth_bounded);

  property p_read_queue_depth_bounded;
    @(posedge clk_i) disable iff (!rst_ni)
      read_level_q <= 32'(Depth);
  endproperty
  assert property (p_read_queue_depth_bounded);

  property p_no_ghost_response_after_reset;
    @(posedge clk_i) $past(!rst_ni) |-> (!axi_in.b_valid && !axi_in.r_valid);
  endproperty
  assert property (p_no_ghost_response_after_reset);

  property p_aw_payload_stable_under_backpressure;
    @(posedge clk_i) disable iff (!rst_ni)
      axi_out.aw_valid && !axi_out.aw_ready |=>
        axi_out.aw_valid && $stable({axi_out.aw_id, axi_out.aw_addr,
                                    axi_out.aw_len, axi_out.aw_size,
                                    axi_out.aw_burst});
  endproperty
  assert property (p_aw_payload_stable_under_backpressure);

  property p_w_payload_stable_under_backpressure;
    @(posedge clk_i) disable iff (!rst_ni)
      axi_out.w_valid && !axi_out.w_ready |=>
        axi_out.w_valid && $stable({axi_out.w_data, axi_out.w_strb,
                                    axi_out.w_last});
  endproperty
  assert property (p_w_payload_stable_under_backpressure);

  property p_ar_payload_stable_under_backpressure;
    @(posedge clk_i) disable iff (!rst_ni)
      axi_out.ar_valid && !axi_out.ar_ready |=>
        axi_out.ar_valid && $stable({axi_out.ar_id, axi_out.ar_addr,
                                    axi_out.ar_len, axi_out.ar_size,
                                    axi_out.ar_burst});
  endproperty
  assert property (p_ar_payload_stable_under_backpressure);
`endif
endmodule
