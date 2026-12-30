// Posted-write-only 32-to-64 adapter for the AHB ingress profile.
//
// Unlike ocn_axi_width_upsizer_32_to_64, this adapter can retire a single
// 32-bit AXI write request into a local queue after its AW/W handshakes.  The
// corresponding 64-bit AW/W may therefore be issued before earlier B
// responses arrive.  IDs pass through unchanged, so downstream B responses
// may return out of order.  Reads remain serialized; the posted AHB core
// presents AR only after its own write-response fence is clear.
module ocn_axi_posted_write_upsizer_32_to_64 #(
  parameter int unsigned AddrWidth = 32,
  parameter int unsigned IdWidth = 5,
  parameter int unsigned UserWidth = 1,
  parameter int unsigned MaxWriteTxns = 4
) (
  input logic clk_i,
  input logic rst_ni,
  AXI_BUS.Slave axi32,
  AXI_BUS.Master axi64
);
  localparam int unsigned PtrWidth = (MaxWriteTxns <= 1) ? 1 : $clog2(MaxWriteTxns);
  localparam int unsigned CountWidth = $clog2(MaxWriteTxns + 1);

  logic [IdWidth-1:0] write_id_q [MaxWriteTxns];
  logic [AddrWidth-1:0] write_addr_q [MaxWriteTxns];
  logic [2:0] write_prot_q [MaxWriteTxns];
  logic [31:0] write_data_q [MaxWriteTxns];
  logic [3:0] write_strb_q [MaxWriteTxns];
  logic [PtrWidth-1:0] write_ptr_q, read_ptr_q, write_data_ptr_q;
  logic [CountWidth-1:0] write_count_q;
  logic [MaxWriteTxns-1:0] write_data_valid_q;
  logic write_data_wait_q;
  logic dispatch_active_q, dispatch_aw_sent_q;

  logic read_active_q, read_ar_sent_q, read_upper_q;
  logic [IdWidth-1:0] read_id_q;
  logic [AddrWidth-1:0] read_addr_q;
  logic [2:0] read_prot_q;

  function automatic logic [PtrWidth-1:0] next_ptr(input logic [PtrWidth-1:0] ptr);
    if (ptr == PtrWidth'(MaxWriteTxns - 1)) return '0;
    return ptr + 1'b1;
  endfunction

  wire up_aw_fire = axi32.aw_valid && axi32.aw_ready;
  wire up_w_fire = axi32.w_valid && axi32.w_ready;
  wire down_aw_fire = axi64.aw_valid && axi64.aw_ready;
  wire down_w_fire = axi64.w_valid && axi64.w_ready;
  wire up_ar_fire = axi32.ar_valid && axi32.ar_ready;
  wire down_ar_fire = axi64.ar_valid && axi64.ar_ready;
  wire down_r_fire = axi64.r_valid && axi64.r_ready;
  wire dispatch_start = !dispatch_active_q && (write_count_q != 0) &&
                        write_data_valid_q[read_ptr_q];

  always_comb begin
    axi32.aw_ready = !write_data_wait_q && (write_count_q < CountWidth'(MaxWriteTxns));
    axi32.w_ready = write_data_wait_q;
    axi32.b_valid = axi64.b_valid;
    axi32.b_id = axi64.b_id;
    axi32.b_resp = axi64.b_resp;
    axi32.b_user = axi64.b_user;
    axi32.ar_ready = !read_active_q && !write_data_wait_q && !dispatch_active_q &&
                     (write_count_q == 0);
    axi32.r_valid = axi64.r_valid && read_active_q && read_ar_sent_q;
    axi32.r_id = axi64.r_id;
    axi32.r_data = read_upper_q ? axi64.r_data[63:32] : axi64.r_data[31:0];
    axi32.r_resp = axi64.r_resp;
    axi32.r_last = axi64.r_last;
    axi32.r_user = axi64.r_user;

    axi64.aw_id = write_id_q[read_ptr_q];
    axi64.aw_addr = write_addr_q[read_ptr_q];
    axi64.aw_len = '0;
    axi64.aw_size = 3'd2;
    axi64.aw_burst = axi_pkg::BURST_INCR;
    axi64.aw_lock = 1'b0;
    axi64.aw_cache = '0;
    axi64.aw_prot = write_prot_q[read_ptr_q];
    axi64.aw_qos = '0;
    axi64.aw_region = '0;
    axi64.aw_atop = '0;
    axi64.aw_user = '0;
    axi64.aw_valid = dispatch_active_q && !dispatch_aw_sent_q;
    axi64.w_data = write_addr_q[read_ptr_q][2] ? {write_data_q[read_ptr_q], 32'b0} :
                                                 {32'b0, write_data_q[read_ptr_q]};
    axi64.w_strb = write_addr_q[read_ptr_q][2] ? {write_strb_q[read_ptr_q], 4'b0} :
                                                 {4'b0, write_strb_q[read_ptr_q]};
    axi64.w_last = 1'b1;
    axi64.w_user = '0;
    axi64.w_valid = dispatch_active_q && dispatch_aw_sent_q;
    axi64.b_ready = axi32.b_ready;

    axi64.ar_id = read_id_q;
    axi64.ar_addr = read_addr_q;
    axi64.ar_len = '0;
    axi64.ar_size = 3'd2;
    axi64.ar_burst = axi_pkg::BURST_INCR;
    axi64.ar_lock = 1'b0;
    axi64.ar_cache = '0;
    axi64.ar_prot = read_prot_q;
    axi64.ar_qos = '0;
    axi64.ar_region = '0;
    axi64.ar_user = '0;
    axi64.ar_valid = read_active_q && !read_ar_sent_q;
    axi64.r_ready = axi32.r_ready && read_active_q && read_ar_sent_q;
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      write_ptr_q <= '0;
      read_ptr_q <= '0;
      write_data_ptr_q <= '0;
      write_count_q <= '0;
      write_data_valid_q <= '0;
      write_data_wait_q <= 1'b0;
      dispatch_active_q <= 1'b0;
      dispatch_aw_sent_q <= 1'b0;
      read_active_q <= 1'b0;
      read_ar_sent_q <= 1'b0;
      read_upper_q <= 1'b0;
      read_id_q <= '0;
      read_addr_q <= '0;
      read_prot_q <= '0;
    end else begin
      unique case ({up_aw_fire, down_w_fire})
        2'b10: write_count_q <= write_count_q + 1'b1;
        2'b01: write_count_q <= write_count_q - 1'b1;
        default: ;
      endcase

      if (up_aw_fire) begin
        write_id_q[write_ptr_q] <= axi32.aw_id;
        write_addr_q[write_ptr_q] <= axi32.aw_addr;
        write_prot_q[write_ptr_q] <= axi32.aw_prot;
        write_data_ptr_q <= write_ptr_q;
        write_ptr_q <= next_ptr(write_ptr_q);
        write_data_wait_q <= 1'b1;
      end
      if (up_w_fire) begin
        write_data_q[write_data_ptr_q] <= axi32.w_data;
        write_strb_q[write_data_ptr_q] <= axi32.w_strb;
        write_data_valid_q[write_data_ptr_q] <= 1'b1;
        write_data_wait_q <= 1'b0;
      end

      if (dispatch_start) begin
        dispatch_active_q <= 1'b1;
        dispatch_aw_sent_q <= 1'b0;
      end
      if (down_aw_fire) dispatch_aw_sent_q <= 1'b1;
      if (down_w_fire) begin
        write_data_valid_q[read_ptr_q] <= 1'b0;
        read_ptr_q <= next_ptr(read_ptr_q);
        dispatch_active_q <= 1'b0;
        dispatch_aw_sent_q <= 1'b0;
      end

      if (up_ar_fire) begin
        read_active_q <= 1'b1;
        read_ar_sent_q <= 1'b0;
        read_id_q <= axi32.ar_id;
        read_addr_q <= axi32.ar_addr;
        read_prot_q <= axi32.ar_prot;
        read_upper_q <= axi32.ar_addr[2];
      end
      if (down_ar_fire) read_ar_sent_q <= 1'b1;
      if (down_r_fire && axi64.r_last) begin
        read_active_q <= 1'b0;
        read_ar_sent_q <= 1'b0;
      end
    end
  end

`ifndef SYNTHESIS
  initial begin
    assert (MaxWriteTxns > 0) else $fatal(1, "MaxWriteTxns must be nonzero");
  end

  property p_write_queue_bounded;
    @(posedge clk_i) disable iff (!rst_ni)
      write_count_q <= CountWidth'(MaxWriteTxns);
  endproperty
  assert property (p_write_queue_bounded);

  property p_read_after_local_write_drain;
    @(posedge clk_i) disable iff (!rst_ni)
      axi64.ar_valid |-> (write_count_q == 0) && !write_data_wait_q && !dispatch_active_q;
  endproperty
  assert property (p_read_after_local_write_drain);
`endif
endmodule
