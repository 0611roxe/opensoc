`include "axi/assign.svh"
`include "axi/typedef.svh"

// The common_cells cdc_fifo_gray destination uses a spill register directly
// in front of an asynchronous array read.  Under a non-integer clock ratio,
// an output handshake can coincide with the spill refill and sample the old
// array index for a second time.  OCN keeps the same Gray-pointer source half,
// but latches each destination item before advancing the read pointer.  This
// makes the CDC payload independent of the spill/refill edge relationship.
module ocn_cdc_fifo_gray_dst #(
  parameter type T = logic,
  parameter int LOG_DEPTH = 3,
  parameter int SYNC_STAGES = 2
) (
  input  logic dst_rst_ni,
  input  logic dst_clk_i,
  output T     dst_data_o,
  output logic dst_valid_o,
  input  logic dst_ready_i,
  input  T [2**LOG_DEPTH-1:0] async_data_i,
  input  logic [LOG_DEPTH:0] async_wptr_i,
  output logic [LOG_DEPTH:0] async_rptr_o
);
  localparam int PtrWidth = LOG_DEPTH + 1;

  T data0_q, data1_q;
  logic valid0_q, valid1_q;
  logic [PtrWidth-1:0] rptr_q, rptr_d, rptr_bin, rptr_next_bin;
  logic [PtrWidth-1:0] wptr, wptr_bin;
  logic fifo_nonempty;

  for (genvar i = 0; i < PtrWidth; i++) begin : gen_sync
    sync #(.STAGES(SYNC_STAGES)) i_sync (
      .clk_i    (dst_clk_i),
      .rst_ni   (dst_rst_ni),
      .serial_i (async_wptr_i[i]),
      .serial_o (wptr[i])
    );
  end

  gray_to_binary #(PtrWidth) i_rptr_g2b (.A(rptr_q), .Z(rptr_bin));
  gray_to_binary #(PtrWidth) i_wptr_g2b (.A(wptr), .Z(wptr_bin));
  assign rptr_next_bin = rptr_bin + 1'b1;
  binary_to_gray #(PtrWidth) i_rptr_b2g (.A(rptr_next_bin), .Z(rptr_d));
  assign fifo_nonempty = (wptr_bin != rptr_bin);
  assign async_rptr_o = rptr_q;
  assign dst_data_o = data0_q;
  assign dst_valid_o = valid0_q;

  // `rptr_q` points to the next item not yet latched into either output
  // register. A pop shifts register 1 into register 0 and may fill register 1
  // from the current FIFO index. The pointer advances only after that item is
  // captured, so a pop/refill edge cannot re-read the item just presented.
  always_ff @(posedge dst_clk_i or negedge dst_rst_ni) begin
    if (!dst_rst_ni) begin
      data0_q  <= T'('0);
      data1_q  <= T'('0);
      valid0_q <= 1'b0;
      valid1_q <= 1'b0;
      rptr_q   <= '0;
    end else if (valid0_q && dst_ready_i) begin
      if (valid1_q) begin
        data0_q  <= data1_q;
        valid0_q <= 1'b1;
        if (fifo_nonempty) begin
          data1_q  <= async_data_i[rptr_bin[LOG_DEPTH-1:0]];
          valid1_q <= 1'b1;
          rptr_q   <= rptr_d;
        end else begin
          valid1_q <= 1'b0;
        end
      end else if (fifo_nonempty) begin
        data0_q  <= async_data_i[rptr_bin[LOG_DEPTH-1:0]];
        valid0_q <= 1'b1;
        valid1_q <= 1'b0;
        rptr_q   <= rptr_d;
      end else begin
        valid0_q <= 1'b0;
        valid1_q <= 1'b0;
      end
    end else if (!valid0_q) begin
      if (fifo_nonempty) begin
        data0_q  <= async_data_i[rptr_bin[LOG_DEPTH-1:0]];
        valid0_q <= 1'b1;
        rptr_q  <= rptr_d;
      end
    end else if (!valid1_q && fifo_nonempty) begin
      data1_q  <= async_data_i[rptr_bin[LOG_DEPTH-1:0]];
      valid1_q <= 1'b1;
      rptr_q   <= rptr_d;
    end
  end

endmodule

module ocn_axi_cdc_dst #(
  parameter int unsigned LogDepth = 1,
  parameter int unsigned SyncStages = 2,
  parameter type aw_chan_t = logic,
  parameter type w_chan_t = logic,
  parameter type b_chan_t = logic,
  parameter type ar_chan_t = logic,
  parameter type r_chan_t = logic,
  parameter type axi_req_t = logic,
  parameter type axi_resp_t = logic
) (
  input aw_chan_t [2**LogDepth-1:0] async_data_slave_aw_data_i,
  input logic [LogDepth:0] async_data_slave_aw_wptr_i,
  output logic [LogDepth:0] async_data_slave_aw_rptr_o,
  input w_chan_t [2**LogDepth-1:0] async_data_slave_w_data_i,
  input logic [LogDepth:0] async_data_slave_w_wptr_i,
  output logic [LogDepth:0] async_data_slave_w_rptr_o,
  output b_chan_t [2**LogDepth-1:0] async_data_slave_b_data_o,
  output logic [LogDepth:0] async_data_slave_b_wptr_o,
  input logic [LogDepth:0] async_data_slave_b_rptr_i,
  input ar_chan_t [2**LogDepth-1:0] async_data_slave_ar_data_i,
  input logic [LogDepth:0] async_data_slave_ar_wptr_i,
  output logic [LogDepth:0] async_data_slave_ar_rptr_o,
  output r_chan_t [2**LogDepth-1:0] async_data_slave_r_data_o,
  output logic [LogDepth:0] async_data_slave_r_wptr_o,
  input logic [LogDepth:0] async_data_slave_r_rptr_i,
  input logic dst_clk_i,
  input logic dst_rst_ni,
  output axi_req_t dst_req_o,
  input axi_resp_t dst_resp_i
);
  ocn_cdc_fifo_gray_dst #(.T(aw_chan_t), .LOG_DEPTH(LogDepth), .SYNC_STAGES(SyncStages))
    i_cdc_fifo_gray_dst_aw (
      .async_data_i(async_data_slave_aw_data_i), .async_wptr_i(async_data_slave_aw_wptr_i),
      .async_rptr_o(async_data_slave_aw_rptr_o), .dst_clk_i, .dst_rst_ni,
      .dst_data_o(dst_req_o.aw), .dst_valid_o(dst_req_o.aw_valid),
      .dst_ready_i(dst_resp_i.aw_ready));

  ocn_cdc_fifo_gray_dst #(.T(w_chan_t), .LOG_DEPTH(LogDepth), .SYNC_STAGES(SyncStages))
    i_cdc_fifo_gray_dst_w (
      .async_data_i(async_data_slave_w_data_i), .async_wptr_i(async_data_slave_w_wptr_i),
      .async_rptr_o(async_data_slave_w_rptr_o), .dst_clk_i, .dst_rst_ni,
      .dst_data_o(dst_req_o.w), .dst_valid_o(dst_req_o.w_valid),
      .dst_ready_i(dst_resp_i.w_ready));

  cdc_fifo_gray_src #(.T(b_chan_t), .LOG_DEPTH(LogDepth), .SYNC_STAGES(SyncStages))
    i_cdc_fifo_gray_src_b (
      .src_clk_i(dst_clk_i), .src_rst_ni(dst_rst_ni), .src_data_i(dst_resp_i.b),
      .src_valid_i(dst_resp_i.b_valid), .src_ready_o(dst_req_o.b_ready),
      .async_data_o(async_data_slave_b_data_o), .async_wptr_o(async_data_slave_b_wptr_o),
      .async_rptr_i(async_data_slave_b_rptr_i));

  ocn_cdc_fifo_gray_dst #(.T(ar_chan_t), .LOG_DEPTH(LogDepth), .SYNC_STAGES(SyncStages))
    i_cdc_fifo_gray_dst_ar (
      .async_data_i(async_data_slave_ar_data_i), .async_wptr_i(async_data_slave_ar_wptr_i),
      .async_rptr_o(async_data_slave_ar_rptr_o), .dst_clk_i, .dst_rst_ni,
      .dst_data_o(dst_req_o.ar), .dst_valid_o(dst_req_o.ar_valid),
      .dst_ready_i(dst_resp_i.ar_ready));

  cdc_fifo_gray_src #(.T(r_chan_t), .LOG_DEPTH(LogDepth), .SYNC_STAGES(SyncStages))
    i_cdc_fifo_gray_src_r (
      .src_clk_i(dst_clk_i), .src_rst_ni(dst_rst_ni), .src_data_i(dst_resp_i.r),
      .src_valid_i(dst_resp_i.r_valid), .src_ready_o(dst_req_o.r_ready),
      .async_data_o(async_data_slave_r_data_o), .async_wptr_o(async_data_slave_r_wptr_o),
      .async_rptr_i(async_data_slave_r_rptr_i));
endmodule

module ocn_axi_cdc_src #(
  parameter int unsigned LogDepth = 1,
  parameter int unsigned SyncStages = 2,
  parameter type aw_chan_t = logic,
  parameter type w_chan_t = logic,
  parameter type b_chan_t = logic,
  parameter type ar_chan_t = logic,
  parameter type r_chan_t = logic,
  parameter type axi_req_t = logic,
  parameter type axi_resp_t = logic
) (
  input logic src_clk_i,
  input logic src_rst_ni,
  input axi_req_t src_req_i,
  input logic src_r_ready_i,
  output axi_resp_t src_resp_o,
  output aw_chan_t [2**LogDepth-1:0] async_data_master_aw_data_o,
  output logic [LogDepth:0] async_data_master_aw_wptr_o,
  input logic [LogDepth:0] async_data_master_aw_rptr_i,
  output w_chan_t [2**LogDepth-1:0] async_data_master_w_data_o,
  output logic [LogDepth:0] async_data_master_w_wptr_o,
  input logic [LogDepth:0] async_data_master_w_rptr_i,
  input b_chan_t [2**LogDepth-1:0] async_data_master_b_data_i,
  input logic [LogDepth:0] async_data_master_b_wptr_i,
  output logic [LogDepth:0] async_data_master_b_rptr_o,
  output ar_chan_t [2**LogDepth-1:0] async_data_master_ar_data_o,
  output logic [LogDepth:0] async_data_master_ar_wptr_o,
  input logic [LogDepth:0] async_data_master_ar_rptr_i,
  input r_chan_t [2**LogDepth-1:0] async_data_master_r_data_i,
  input logic [LogDepth:0] async_data_master_r_wptr_i,
  output logic [LogDepth:0] async_data_master_r_rptr_o
);
  cdc_fifo_gray_src #(.T(aw_chan_t), .LOG_DEPTH(LogDepth), .SYNC_STAGES(SyncStages))
    i_cdc_fifo_gray_src_aw (
      .src_clk_i, .src_rst_ni, .src_data_i(src_req_i.aw),
      .src_valid_i(src_req_i.aw_valid), .src_ready_o(src_resp_o.aw_ready),
      .async_data_o(async_data_master_aw_data_o), .async_wptr_o(async_data_master_aw_wptr_o),
      .async_rptr_i(async_data_master_aw_rptr_i));

  cdc_fifo_gray_src #(.T(w_chan_t), .LOG_DEPTH(LogDepth), .SYNC_STAGES(SyncStages))
    i_cdc_fifo_gray_src_w (
      .src_clk_i, .src_rst_ni, .src_data_i(src_req_i.w),
      .src_valid_i(src_req_i.w_valid), .src_ready_o(src_resp_o.w_ready),
      .async_data_o(async_data_master_w_data_o), .async_wptr_o(async_data_master_w_wptr_o),
      .async_rptr_i(async_data_master_w_rptr_i));

  ocn_cdc_fifo_gray_dst #(.T(b_chan_t), .LOG_DEPTH(LogDepth), .SYNC_STAGES(SyncStages))
    i_cdc_fifo_gray_dst_b (
      .async_data_i(async_data_master_b_data_i), .async_wptr_i(async_data_master_b_wptr_i),
      .async_rptr_o(async_data_master_b_rptr_o), .dst_clk_i(src_clk_i),
      .dst_rst_ni(src_rst_ni), .dst_data_o(src_resp_o.b),
      .dst_valid_o(src_resp_o.b_valid), .dst_ready_i(src_req_i.b_ready));

  cdc_fifo_gray_src #(.T(ar_chan_t), .LOG_DEPTH(LogDepth), .SYNC_STAGES(SyncStages))
    i_cdc_fifo_gray_src_ar (
      .src_clk_i, .src_rst_ni, .src_data_i(src_req_i.ar),
      .src_valid_i(src_req_i.ar_valid), .src_ready_o(src_resp_o.ar_ready),
      .async_data_o(async_data_master_ar_data_o), .async_wptr_o(async_data_master_ar_wptr_o),
      .async_rptr_i(async_data_master_ar_rptr_i));

  ocn_cdc_fifo_gray_dst #(.T(r_chan_t), .LOG_DEPTH(LogDepth), .SYNC_STAGES(SyncStages))
    i_cdc_fifo_gray_dst_r (
      .async_data_i(async_data_master_r_data_i), .async_wptr_i(async_data_master_r_wptr_i),
      .async_rptr_o(async_data_master_r_rptr_o), .dst_clk_i(src_clk_i),
      .dst_rst_ni(src_rst_ni), .dst_data_o(src_resp_o.r),
      .dst_valid_o(src_resp_o.r_valid), .dst_ready_i(src_r_ready_i));

endmodule

module ocn_axi_cdc #(
  parameter type aw_chan_t = logic,
  parameter type w_chan_t = logic,
  parameter type b_chan_t = logic,
  parameter type ar_chan_t = logic,
  parameter type r_chan_t = logic,
  parameter type axi_req_t = logic,
  parameter type axi_resp_t = logic,
  parameter int unsigned LogDepth = 1,
  parameter int unsigned SyncStages = 2
) (
  input logic src_clk_i,
  input logic src_rst_ni,
  input logic counter_clear_i,
  input axi_req_t src_req_i,
  input logic src_r_ready_i,
  output axi_resp_t src_resp_o,
  input logic dst_clk_i,
  input logic dst_rst_ni,
  output axi_req_t dst_req_o,
  input axi_resp_t dst_resp_i,
  output logic [31:0] command_fifo_hwm_o,
  output logic [31:0] source_wait_cycles_o,
  output logic [31:0] destination_command_wait_cycles_o,
  output logic [31:0] destination_response_wait_cycles_o,
  output logic destination_clock_active_o,
  output logic destination_clear_pending_o,
  output logic overflow_sticky_o
);
  aw_chan_t [2**LogDepth-1:0] async_data_aw_data;
  w_chan_t  [2**LogDepth-1:0] async_data_w_data;
  b_chan_t  [2**LogDepth-1:0] async_data_b_data;
  ar_chan_t [2**LogDepth-1:0] async_data_ar_data;
  r_chan_t  [2**LogDepth-1:0] async_data_r_data;
  logic [LogDepth:0] async_data_aw_wptr, async_data_aw_rptr;
  logic [LogDepth:0] async_data_w_wptr, async_data_w_rptr;
  logic [LogDepth:0] async_data_b_wptr, async_data_b_rptr;
  logic [LogDepth:0] async_data_ar_wptr, async_data_ar_rptr;
  logic [LogDepth:0] async_data_r_wptr, async_data_r_rptr;
  logic [LogDepth:0] aw_rptr_sync, ar_rptr_sync;
  logic [LogDepth:0] aw_wptr_bin, aw_rptr_bin, ar_wptr_bin, ar_rptr_bin;
  logic [LogDepth:0] aw_level, ar_level;
  logic [LogDepth+1:0] command_level;
  logic command_wait;
  logic source_overflow_sticky_q;
  logic counter_clear_toggle_q, counter_clear_toggle_sync;
  logic counter_clear_toggle_seen_q;
  logic counter_clear_ack_q, counter_clear_ack_sync;
  logic heartbeat_request_q, heartbeat_request_sync;
  logic heartbeat_ack_q, heartbeat_ack_sync, heartbeat_ack_seen_q;
  logic [3:0] heartbeat_request_div_q;
  logic [6:0] heartbeat_timeout_q;
  logic destination_command_wait, destination_response_wait;
  logic [31:0] destination_command_wait_q, destination_response_wait_q;
  logic [31:0] destination_command_wait_gray, destination_response_wait_gray;
  logic [31:0] destination_command_wait_gray_q, destination_response_wait_gray_q;
  logic [31:0] destination_command_wait_gray_sync, destination_response_wait_gray_sync;
  logic destination_overflow_q, destination_overflow_sync;

  for (genvar bit_index = 0; bit_index <= LogDepth; bit_index++) begin : gen_pointer_sync
    sync #(.STAGES(SyncStages), .ResetValue(1'b0)) i_aw_rptr_sync (
      .clk_i(src_clk_i), .rst_ni(src_rst_ni),
      .serial_i(async_data_aw_rptr[bit_index]), .serial_o(aw_rptr_sync[bit_index])
    );
    sync #(.STAGES(SyncStages), .ResetValue(1'b0)) i_ar_rptr_sync (
      .clk_i(src_clk_i), .rst_ni(src_rst_ni),
      .serial_i(async_data_ar_rptr[bit_index]), .serial_o(ar_rptr_sync[bit_index])
    );
  end
  gray_to_binary #(.N(LogDepth + 1)) i_aw_wptr_decode (.A(async_data_aw_wptr), .Z(aw_wptr_bin));
  gray_to_binary #(.N(LogDepth + 1)) i_aw_rptr_decode (.A(aw_rptr_sync), .Z(aw_rptr_bin));
  gray_to_binary #(.N(LogDepth + 1)) i_ar_wptr_decode (.A(async_data_ar_wptr), .Z(ar_wptr_bin));
  gray_to_binary #(.N(LogDepth + 1)) i_ar_rptr_decode (.A(ar_rptr_sync), .Z(ar_rptr_bin));
  // Keep each subtraction at pointer width so wraparound is modulo
  // 2**(LogDepth+1). Context-extending the operands before subtraction would
  // turn a legal wrapped level into an apparent value larger than the FIFO.
  assign aw_level = aw_wptr_bin - aw_rptr_bin;
  assign ar_level = ar_wptr_bin - ar_rptr_bin;
  assign command_level = {1'b0, aw_level} + {1'b0, ar_level};
  assign command_wait = (src_req_i.aw_valid && !src_resp_o.aw_ready) ||
                        (src_req_i.ar_valid && !src_resp_o.ar_ready);
  assign destination_command_wait =
      (dst_req_o.aw_valid && !dst_resp_i.aw_ready) ||
      (dst_req_o.ar_valid && !dst_resp_i.ar_ready);
  assign destination_response_wait =
      (dst_resp_i.b_valid && !dst_req_o.b_ready) ||
      (dst_resp_i.r_valid && !dst_req_o.r_ready);

  always_ff @(posedge src_clk_i or negedge src_rst_ni) begin
    if (!src_rst_ni)
      counter_clear_toggle_q <= 1'b0;
    else if (counter_clear_i === 1'b1)
      counter_clear_toggle_q <= ~counter_clear_toggle_q;
  end

  // A low-rate ping/ack handshake proves that the destination clock is
  // advancing. Toggling only after the previous ping is acknowledged avoids
  // aliasing when source and destination clocks have an integer ratio.
  always_ff @(posedge src_clk_i or negedge src_rst_ni) begin
    if (!src_rst_ni) begin
      heartbeat_request_q <= 1'b0;
      heartbeat_request_div_q <= '0;
      heartbeat_ack_seen_q <= 1'b0;
      heartbeat_timeout_q <= '0;
      destination_clock_active_o <= 1'b0;
    end else begin
      if (heartbeat_ack_sync != heartbeat_ack_seen_q) begin
        heartbeat_ack_seen_q <= heartbeat_ack_sync;
        heartbeat_timeout_q <= '0;
        destination_clock_active_o <= 1'b1;
      end else if (heartbeat_timeout_q == 7'd63) begin
        destination_clock_active_o <= 1'b0;
      end else begin
        heartbeat_timeout_q <= heartbeat_timeout_q + 1'b1;
      end
      if (heartbeat_ack_sync == heartbeat_request_q) begin
        if (heartbeat_request_div_q == 4'd15) begin
          heartbeat_request_q <= ~heartbeat_request_q;
          heartbeat_request_div_q <= '0;
        end else begin
          heartbeat_request_div_q <= heartbeat_request_div_q + 1'b1;
        end
      end else begin
        heartbeat_request_div_q <= '0;
      end
    end
  end

  sync #(.STAGES(SyncStages), .ResetValue(1'b0)) i_counter_clear_sync (
    .clk_i(dst_clk_i), .rst_ni(dst_rst_ni), .serial_i(counter_clear_toggle_q),
    .serial_o(counter_clear_toggle_sync)
  );
  sync #(.STAGES(SyncStages), .ResetValue(1'b0)) i_heartbeat_request_sync (
    .clk_i(dst_clk_i), .rst_ni(dst_rst_ni), .serial_i(heartbeat_request_q),
    .serial_o(heartbeat_request_sync)
  );

  always_ff @(posedge dst_clk_i or negedge dst_rst_ni) begin
    if (!dst_rst_ni)
      heartbeat_ack_q <= 1'b0;
    else
      heartbeat_ack_q <= heartbeat_request_sync;
  end

  sync #(.STAGES(SyncStages), .ResetValue(1'b0)) i_heartbeat_ack_sync (
    .clk_i(src_clk_i), .rst_ni(src_rst_ni), .serial_i(heartbeat_ack_q),
    .serial_o(heartbeat_ack_sync)
  );

  always_ff @(posedge dst_clk_i or negedge dst_rst_ni) begin
    if (!dst_rst_ni) begin
      counter_clear_toggle_seen_q <= 1'b0;
      counter_clear_ack_q <= 1'b0;
      destination_command_wait_q <= '0;
      destination_response_wait_q <= '0;
      destination_command_wait_gray_q <= '0;
      destination_response_wait_gray_q <= '0;
      destination_overflow_q <= 1'b0;
    end else if (counter_clear_toggle_sync != counter_clear_toggle_seen_q) begin
      counter_clear_toggle_seen_q <= counter_clear_toggle_sync;
      counter_clear_ack_q <= counter_clear_toggle_sync;
      destination_command_wait_q <= '0;
      destination_response_wait_q <= '0;
      destination_command_wait_gray_q <= '0;
      destination_response_wait_gray_q <= '0;
      destination_overflow_q <= 1'b0;
    end else begin
      // Register Gray values in their source domain.  A combinational
      // binary-to-Gray path directly into a synchronizer can glitch while
      // several binary counter bits settle, defeating the one-bit Gray CDC
      // contract even though the steady-state code changes by one bit.
      destination_command_wait_gray_q <= destination_command_wait_gray;
      destination_response_wait_gray_q <= destination_response_wait_gray;
      if (destination_command_wait) begin
        if (destination_command_wait_q == 32'hffff_ffff)
          destination_overflow_q <= 1'b1;
        else
          destination_command_wait_q <= destination_command_wait_q + 32'd1;
      end
      if (destination_response_wait) begin
        if (destination_response_wait_q == 32'hffff_ffff)
          destination_overflow_q <= 1'b1;
        else
          destination_response_wait_q <= destination_response_wait_q + 32'd1;
      end
    end
  end

  binary_to_gray #(.N(32)) i_destination_command_wait_encode (
    .A(destination_command_wait_q), .Z(destination_command_wait_gray)
  );
  binary_to_gray #(.N(32)) i_destination_response_wait_encode (
    .A(destination_response_wait_q), .Z(destination_response_wait_gray)
  );
  for (genvar counter_bit = 0; counter_bit < 32; counter_bit++) begin : gen_counter_sync
    sync #(.STAGES(SyncStages), .ResetValue(1'b0)) i_destination_command_wait_sync (
      .clk_i(src_clk_i), .rst_ni(src_rst_ni),
      .serial_i(destination_command_wait_gray_q[counter_bit]),
      .serial_o(destination_command_wait_gray_sync[counter_bit])
    );
    sync #(.STAGES(SyncStages), .ResetValue(1'b0)) i_destination_response_wait_sync (
      .clk_i(src_clk_i), .rst_ni(src_rst_ni),
      .serial_i(destination_response_wait_gray_q[counter_bit]),
      .serial_o(destination_response_wait_gray_sync[counter_bit])
    );
  end
  gray_to_binary #(.N(32)) i_destination_command_wait_decode (
    .A(destination_command_wait_gray_sync), .Z(destination_command_wait_cycles_o)
  );
  gray_to_binary #(.N(32)) i_destination_response_wait_decode (
    .A(destination_response_wait_gray_sync), .Z(destination_response_wait_cycles_o)
  );
  sync #(.STAGES(SyncStages), .ResetValue(1'b0)) i_destination_overflow_sync (
    .clk_i(src_clk_i), .rst_ni(src_rst_ni), .serial_i(destination_overflow_q),
    .serial_o(destination_overflow_sync)
  );
  sync #(.STAGES(SyncStages), .ResetValue(1'b0)) i_counter_clear_ack_sync (
    .clk_i(src_clk_i), .rst_ni(src_rst_ni), .serial_i(counter_clear_ack_q),
    .serial_o(counter_clear_ack_sync)
  );
  assign destination_clear_pending_o = counter_clear_ack_sync != counter_clear_toggle_q;
  assign overflow_sticky_o = source_overflow_sticky_q | destination_overflow_sync;

  always_ff @(posedge src_clk_i or negedge src_rst_ni) begin
    if (!src_rst_ni) begin
      command_fifo_hwm_o <= '0;
      source_wait_cycles_o <= '0;
      source_overflow_sticky_q <= 1'b0;
    end else if (counter_clear_i === 1'b1) begin
      command_fifo_hwm_o <= 32'(command_level);
      source_wait_cycles_o <= '0;
      source_overflow_sticky_q <= 1'b0;
    end else begin
      if (32'(command_level) > command_fifo_hwm_o)
        command_fifo_hwm_o <= 32'(command_level);
      if (command_wait) begin
        if (source_wait_cycles_o == 32'hffff_ffff)
          source_overflow_sticky_q <= 1'b1;
        else
          source_wait_cycles_o <= source_wait_cycles_o + 32'd1;
      end
    end
  end

  ocn_axi_cdc_src #(
    .aw_chan_t(aw_chan_t), .w_chan_t(w_chan_t), .b_chan_t(b_chan_t),
    .ar_chan_t(ar_chan_t), .r_chan_t(r_chan_t), .axi_req_t(axi_req_t),
    .axi_resp_t(axi_resp_t), .LogDepth(LogDepth), .SyncStages(SyncStages)
  ) i_axi_cdc_src (
    .src_clk_i, .src_rst_ni, .src_req_i(src_req_i), .src_r_ready_i(src_r_ready_i),
    .src_resp_o,
    (* async *) .async_data_master_aw_data_o(async_data_aw_data),
    (* async *) .async_data_master_aw_wptr_o(async_data_aw_wptr),
    (* async *) .async_data_master_aw_rptr_i(async_data_aw_rptr),
    (* async *) .async_data_master_w_data_o(async_data_w_data),
    (* async *) .async_data_master_w_wptr_o(async_data_w_wptr),
    (* async *) .async_data_master_w_rptr_i(async_data_w_rptr),
    (* async *) .async_data_master_b_data_i(async_data_b_data),
    (* async *) .async_data_master_b_wptr_i(async_data_b_wptr),
    (* async *) .async_data_master_b_rptr_o(async_data_b_rptr),
    (* async *) .async_data_master_ar_data_o(async_data_ar_data),
    (* async *) .async_data_master_ar_wptr_o(async_data_ar_wptr),
    (* async *) .async_data_master_ar_rptr_i(async_data_ar_rptr),
    (* async *) .async_data_master_r_data_i(async_data_r_data),
    (* async *) .async_data_master_r_wptr_i(async_data_r_wptr),
    (* async *) .async_data_master_r_rptr_o(async_data_r_rptr)
  );

  ocn_axi_cdc_dst #(
    .aw_chan_t(aw_chan_t), .w_chan_t(w_chan_t), .b_chan_t(b_chan_t),
    .ar_chan_t(ar_chan_t), .r_chan_t(r_chan_t), .axi_req_t(axi_req_t),
    .axi_resp_t(axi_resp_t), .LogDepth(LogDepth), .SyncStages(SyncStages)
  ) i_axi_cdc_dst (
    (* async *) .async_data_slave_aw_data_i(async_data_aw_data),
    (* async *) .async_data_slave_aw_wptr_i(async_data_aw_wptr),
    (* async *) .async_data_slave_aw_rptr_o(async_data_aw_rptr),
    (* async *) .async_data_slave_w_data_i(async_data_w_data),
    (* async *) .async_data_slave_w_wptr_i(async_data_w_wptr),
    (* async *) .async_data_slave_w_rptr_o(async_data_w_rptr),
    (* async *) .async_data_slave_b_data_o(async_data_b_data),
    (* async *) .async_data_slave_b_wptr_o(async_data_b_wptr),
    (* async *) .async_data_slave_b_rptr_i(async_data_b_rptr),
    (* async *) .async_data_slave_ar_data_i(async_data_ar_data),
    (* async *) .async_data_slave_ar_wptr_i(async_data_ar_wptr),
    (* async *) .async_data_slave_ar_rptr_o(async_data_ar_rptr),
    (* async *) .async_data_slave_r_data_o(async_data_r_data),
    (* async *) .async_data_slave_r_wptr_o(async_data_r_wptr),
    (* async *) .async_data_slave_r_rptr_i(async_data_r_rptr),
    .dst_clk_i, .dst_rst_ni, .dst_req_o, .dst_resp_i
  );
endmodule

module ocn_axi_cdc_intf #(
  parameter int unsigned AXI_ID_WIDTH = 0,
  parameter int unsigned AXI_ADDR_WIDTH = 0,
  parameter int unsigned AXI_DATA_WIDTH = 0,
  parameter int unsigned AXI_USER_WIDTH = 0,
  parameter int unsigned LOG_DEPTH = 1,
  parameter int unsigned SYNC_STAGES = 2
) (
  input logic src_clk_i,
  input logic src_rst_ni,
  input logic counter_clear_i,
  AXI_BUS.Slave src,
  input logic dst_clk_i,
  input logic dst_rst_ni,
  AXI_BUS.Master dst,
  output logic [31:0] command_fifo_hwm_o,
  output logic [31:0] source_wait_cycles_o,
  output logic [31:0] destination_command_wait_cycles_o,
  output logic [31:0] destination_response_wait_cycles_o,
  output logic destination_clock_active_o,
  output logic destination_clear_pending_o,
  output logic overflow_sticky_o
);
  typedef logic [AXI_ID_WIDTH-1:0] id_t;
  typedef logic [AXI_ADDR_WIDTH-1:0] addr_t;
  typedef logic [AXI_DATA_WIDTH-1:0] data_t;
  typedef logic [AXI_DATA_WIDTH/8-1:0] strb_t;
  typedef logic [AXI_USER_WIDTH-1:0] user_t;
  `AXI_TYPEDEF_AW_CHAN_T(aw_chan_t, addr_t, id_t, user_t)
  `AXI_TYPEDEF_W_CHAN_T(w_chan_t, data_t, strb_t, user_t)
  `AXI_TYPEDEF_B_CHAN_T(b_chan_t, id_t, user_t)
  `AXI_TYPEDEF_AR_CHAN_T(ar_chan_t, addr_t, id_t, user_t)
  `AXI_TYPEDEF_R_CHAN_T(r_chan_t, data_t, id_t, user_t)
  `AXI_TYPEDEF_REQ_T(req_t, aw_chan_t, w_chan_t, ar_chan_t)
  `AXI_TYPEDEF_RESP_T(resp_t, b_chan_t, r_chan_t)

  req_t src_req, dst_req;
  resp_t src_resp, dst_resp;
  `AXI_ASSIGN_TO_AW(src_req.aw, src)
  assign src_req.aw_valid = src.aw_valid;
  `AXI_ASSIGN_TO_W(src_req.w, src)
  assign src_req.w_valid = src.w_valid;
  assign src_req.b_ready = src.b_ready;
  `AXI_ASSIGN_TO_AR(src_req.ar, src)
  assign src_req.ar_valid = src.ar_valid;
  assign src_req.r_ready = src.r_ready;
  `AXI_ASSIGN_FROM_RESP(src, src_resp)
  `AXI_ASSIGN_FROM_REQ(dst, dst_req)
  `AXI_ASSIGN_TO_RESP(dst_resp, dst)

  ocn_axi_cdc #(
    .aw_chan_t(aw_chan_t), .w_chan_t(w_chan_t), .b_chan_t(b_chan_t),
    .ar_chan_t(ar_chan_t), .r_chan_t(r_chan_t), .axi_req_t(req_t),
    .axi_resp_t(resp_t), .LogDepth(LOG_DEPTH), .SyncStages(SYNC_STAGES)
  ) i_axi_cdc (
    .src_clk_i, .src_rst_ni, .counter_clear_i, .src_req_i(src_req), .src_r_ready_i(src.r_ready),
    .src_resp_o(src_resp),
    .dst_clk_i, .dst_rst_ni, .dst_req_o(dst_req), .dst_resp_i(dst_resp),
    .command_fifo_hwm_o, .source_wait_cycles_o, .destination_command_wait_cycles_o,
    .destination_response_wait_cycles_o, .destination_clock_active_o,
    .destination_clear_pending_o, .overflow_sticky_o
  );

endmodule

// AXI4 clock-domain ingress used between an independently clocked initiator
// and the normalized shared-fabric clock domain.
module ocn_axi_ingress_cdc #(
  parameter int unsigned IdWidth = 4,
  parameter int unsigned AddrWidth = 32,
  parameter int unsigned DataWidth = 32,
  parameter int unsigned UserWidth = 1,
  parameter int unsigned LogDepth = 2,
  parameter int unsigned SyncStages = 2
) (
  input logic src_clk_i,
  input logic src_rst_ni,
  input logic counter_clear_i,
  AXI_BUS.Slave src_axi,
  input logic fabric_clk_i,
  input logic fabric_rst_ni,
  AXI_BUS.Master fabric_axi,
  output logic [31:0] command_fifo_hwm_o,
  output logic [31:0] source_wait_cycles_o,
  output logic [31:0] destination_command_wait_cycles_o,
  output logic [31:0] destination_response_wait_cycles_o,
  output logic destination_clock_active_o,
  output logic destination_clear_pending_o,
  output logic overflow_sticky_o
);

  ocn_axi_cdc_intf #(
    .AXI_ID_WIDTH(IdWidth),
    .AXI_ADDR_WIDTH(AddrWidth),
    .AXI_DATA_WIDTH(DataWidth),
    .AXI_USER_WIDTH(UserWidth),
    .LOG_DEPTH(LogDepth),
    .SYNC_STAGES(SyncStages)
  ) i_axi_cdc (
    .src_clk_i(src_clk_i),
    .src_rst_ni(src_rst_ni),
    .counter_clear_i,
    .src(src_axi),
    .dst_clk_i(fabric_clk_i),
    .dst_rst_ni(fabric_rst_ni),
    .dst(fabric_axi),
    .command_fifo_hwm_o, .source_wait_cycles_o, .destination_command_wait_cycles_o,
    .destination_response_wait_cycles_o, .destination_clock_active_o,
    .destination_clear_pending_o, .overflow_sticky_o
  );

endmodule
