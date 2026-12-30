// Optional AHB-Lite posted-write ingress.
//
// AHB-Lite cannot associate a delayed AXI B response with a retired AHB
// data phase.  This core therefore has deliberately different semantics from
// ocn_ahb_lite_to_axi_master_core: writes return OKAY when their data enters
// the local FIFO, while AXI B errors are reported through sticky counters.
// Reads are fences: all preceding posted writes must retire before AR issues.
module ocn_ahb_lite_to_axi_posted_write_core #(
  parameter int unsigned AddrWidth = 32,
  parameter int unsigned DataWidth = 32,
  parameter int unsigned IdWidth = 5,
  parameter int unsigned CommandDepth = 4,
  parameter logic [IdWidth-1:0] ReadId = '0,
  parameter bit DefaultNonSecure = 1'b1
) (
  input logic clk_i,
  input logic rst_ni,
  input logic enable_i,
  input logic counter_clear_i,

  input logic [AddrWidth-1:0] haddr_i,
  input logic [1:0] htrans_i,
  /* verilator lint_off UNUSEDSIGNAL */
  input logic [2:0] hburst_i,
  /* verilator lint_on UNUSEDSIGNAL */
  input logic hwrite_i,
  input logic [2:0] hsize_i,
  input logic [3:0] hprot_i,
  input logic [DataWidth-1:0] hwdata_i,
  output logic hready_o,
  output logic [DataWidth-1:0] hrdata_o,
  output logic hresp_o,

  output logic [IdWidth-1:0] aw_id_o,
  output logic [AddrWidth-1:0] aw_addr_o,
  output logic [7:0] aw_len_o,
  output logic [2:0] aw_size_o,
  output logic [1:0] aw_burst_o,
  output logic aw_lock_o,
  output logic [3:0] aw_cache_o,
  output logic [2:0] aw_prot_o,
  output logic aw_valid_o,
  input logic aw_ready_i,
  output logic [DataWidth-1:0] w_data_o,
  output logic [DataWidth/8-1:0] w_strb_o,
  output logic w_last_o,
  output logic w_valid_o,
  input logic w_ready_i,
  input logic [IdWidth-1:0] b_id_i,
  input logic [1:0] b_resp_i,
  input logic b_valid_i,
  output logic b_ready_o,

  output logic [IdWidth-1:0] ar_id_o,
  output logic [AddrWidth-1:0] ar_addr_o,
  output logic [7:0] ar_len_o,
  output logic [2:0] ar_size_o,
  output logic [1:0] ar_burst_o,
  output logic ar_lock_o,
  output logic [3:0] ar_cache_o,
  output logic [2:0] ar_prot_o,
  output logic ar_valid_o,
  input logic ar_ready_i,
  input logic [IdWidth-1:0] r_id_i,
  input logic [DataWidth-1:0] r_data_i,
  input logic [1:0] r_resp_i,
  input logic r_last_i,
  input logic r_valid_i,
  output logic r_ready_o,

  output logic idle_o,
  output logic [31:0] protocol_error_count_o,
  output logic [31:0] axi_error_count_o,
  output logic [31:0] posted_axi_error_count_o,
  output logic posted_axi_error_sticky_o,
  output logic [$clog2(CommandDepth + 1)-1:0] command_level_o,
  output logic [$clog2((1 << IdWidth) + 1)-1:0] write_outstanding_o
);
  localparam logic [1:0] HTRANS_NONSEQ = 2'b10;
  localparam logic [1:0] HTRANS_SEQ = 2'b11;
  localparam logic [1:0] AXI_RESP_OKAY = 2'b00;
  localparam logic [1:0] AXI_BURST_INCR = 2'b01;
  localparam int unsigned PtrWidth = (CommandDepth <= 1) ? 1 : $clog2(CommandDepth);
  localparam int unsigned CmdCountWidth = $clog2(CommandDepth + 1);
  localparam int unsigned IdCount = 1 << IdWidth;
  localparam int unsigned MaxTransferSize = $clog2(DataWidth / 8);

  logic [AddrWidth-1:0] cmd_addr_q [CommandDepth];
  logic [2:0] cmd_size_q [CommandDepth];
  logic [3:0] cmd_prot_q [CommandDepth];
  logic [DataWidth-1:0] cmd_data_q [CommandDepth];
  logic [PtrWidth-1:0] cmd_wr_ptr_q, cmd_rd_ptr_q;
  logic [CmdCountWidth-1:0] cmd_count_q;

  // AHB has separate address and write-data phases.  This register holds the
  // address phase until the next cycle supplies its corresponding HWDATA.
  logic write_capture_valid_q;
  logic [AddrWidth-1:0] write_capture_addr_q;
  logic [2:0] write_capture_size_q;
  logic [3:0] write_capture_prot_q;

  logic write_active_q, write_aw_sent_q;
  logic [IdWidth-1:0] write_id_q, next_id_q;
  logic [IdCount-1:0] id_busy_q;
  logic [$clog2(IdCount + 1)-1:0] write_outstanding_q;

  logic read_wait_q, read_ar_sent_q;
  logic [AddrWidth-1:0] read_addr_q;
  logic [2:0] read_size_q;
  logic [3:0] read_prot_q;
  logic [DataWidth-1:0] read_data_q;
  logic [1:0] read_error_phase_q;

  function automatic logic [2:0] map_prot(input logic [1:0] hprot);
    return {~hprot[0], DefaultNonSecure, ~hprot[1]};
  endfunction

  function automatic logic [3:0] map_cache(input logic [1:0] hprot);
    return {hprot[1], 1'b0, hprot[0], hprot[0]};
  endfunction

  function automatic logic [DataWidth/8-1:0] write_strobe(
    input logic [$clog2(DataWidth/8)-1:0] address_low,
    input logic [2:0] size
  );
    logic [DataWidth/8-1:0] strobe;
    int unsigned bytes;
    begin
      strobe = '0;
      bytes = 1 << size;
      for (int unsigned index = 0; index < DataWidth/8; index++)
        if (index >= int'(address_low) && index < int'(address_low) + bytes)
          strobe[index] = 1'b1;
      return strobe;
    end
  endfunction

  function automatic logic [PtrWidth-1:0] next_ptr(input logic [PtrWidth-1:0] ptr);
    if (ptr == PtrWidth'(CommandDepth - 1)) return '0;
    return ptr + 1'b1;
  endfunction

  wire ahb_transfer = (htrans_i == HTRANS_NONSEQ) || (htrans_i == HTRANS_SEQ);
  wire write_push = write_capture_valid_q && hready_o;
  wire write_pop = write_active_q && write_aw_sent_q && w_ready_i;
  wire b_fire = b_valid_i && b_ready_o;
  wire write_fence_clear = (cmd_count_q == 0) && !write_capture_valid_q &&
                           !write_active_q && (write_outstanding_q == 0);

  always_comb begin
    hready_o = !read_wait_q && (read_error_phase_q == 0) &&
               !(write_capture_valid_q && (cmd_count_q == CmdCountWidth'(CommandDepth)));
    hresp_o = 1'b0;
    hrdata_o = read_data_q;
    if (read_error_phase_q == 1) begin
      hready_o = 1'b0;
      hresp_o = 1'b1;
    end else if (read_error_phase_q == 2) begin
      hready_o = 1'b1;
      hresp_o = 1'b1;
    end else if (read_wait_q && read_ar_sent_q && r_valid_i) begin
      hrdata_o = r_data_i;
      // Do not accept a new pipelined AHB address in the same cycle that the
      // AXI R handshake clears read_wait_q.  The sequential block below
      // retires that read after address capture; advertising HREADY here
      // would make a following HTRANS appear accepted and then overwrite its
      // newly asserted read_wait_q.  Holding HREADY for this one response
      // cycle makes the AHB master retain the next address until the state is
      // ready, preserving contiguous DMA read bursts.
      hready_o = 1'b0;
      hresp_o = (r_resp_i != AXI_RESP_OKAY);
    end

    aw_id_o = write_id_q;
    aw_addr_o = cmd_addr_q[cmd_rd_ptr_q];
    aw_len_o = '0;
    aw_size_o = cmd_size_q[cmd_rd_ptr_q];
    aw_burst_o = AXI_BURST_INCR;
    aw_lock_o = 1'b0;
    aw_cache_o = map_cache(cmd_prot_q[cmd_rd_ptr_q][3:2]);
    aw_prot_o = map_prot(cmd_prot_q[cmd_rd_ptr_q][1:0]);
    aw_valid_o = write_active_q && !write_aw_sent_q;
    w_data_o = cmd_data_q[cmd_rd_ptr_q];
    w_strb_o = write_strobe(cmd_addr_q[cmd_rd_ptr_q][$clog2(DataWidth/8)-1:0],
                             cmd_size_q[cmd_rd_ptr_q]);
    w_last_o = 1'b1;
    w_valid_o = write_active_q && write_aw_sent_q;
    b_ready_o = 1'b1;

    ar_id_o = ReadId;
    ar_addr_o = read_addr_q;
    ar_len_o = '0;
    ar_size_o = read_size_q;
    ar_burst_o = AXI_BURST_INCR;
    ar_lock_o = 1'b0;
    ar_cache_o = map_cache(read_prot_q[3:2]);
    ar_prot_o = map_prot(read_prot_q[1:0]);
    ar_valid_o = read_wait_q && !read_ar_sent_q && write_fence_clear;
    r_ready_o = read_wait_q && read_ar_sent_q;
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    logic aw_fire;
    logic ar_fire;
    if (!rst_ni) begin
      cmd_wr_ptr_q <= '0;
      cmd_rd_ptr_q <= '0;
      cmd_count_q <= '0;
      write_capture_valid_q <= 1'b0;
      write_capture_addr_q <= '0;
      write_capture_size_q <= '0;
      write_capture_prot_q <= '0;
      write_active_q <= 1'b0;
      write_aw_sent_q <= 1'b0;
      write_id_q <= '0;
      next_id_q <= '0;
      id_busy_q <= '0;
      write_outstanding_q <= '0;
      read_wait_q <= 1'b0;
      read_ar_sent_q <= 1'b0;
      read_addr_q <= '0;
      read_size_q <= '0;
      read_prot_q <= '0;
      read_data_q <= '0;
      read_error_phase_q <= '0;
      protocol_error_count_o <= '0;
      axi_error_count_o <= '0;
      posted_axi_error_count_o <= '0;
      posted_axi_error_sticky_o <= 1'b0;
    end else begin
      aw_fire = aw_valid_o && aw_ready_i;
      ar_fire = ar_valid_o && ar_ready_i;
      if (counter_clear_i) begin
        protocol_error_count_o <= '0;
        axi_error_count_o <= '0;
        posted_axi_error_count_o <= '0;
        posted_axi_error_sticky_o <= 1'b0;
      end

      // FIFO push/pop may occur together when a following write data phase
      // arrives as the current AXI W beat is accepted.
      unique case ({write_push, write_pop})
        2'b10: cmd_count_q <= cmd_count_q + 1'b1;
        2'b01: cmd_count_q <= cmd_count_q - 1'b1;
        default: ;
      endcase
      if (write_push) begin
        cmd_addr_q[cmd_wr_ptr_q] <= write_capture_addr_q;
        cmd_size_q[cmd_wr_ptr_q] <= write_capture_size_q;
        cmd_prot_q[cmd_wr_ptr_q] <= write_capture_prot_q;
        cmd_data_q[cmd_wr_ptr_q] <= hwdata_i;
        cmd_wr_ptr_q <= next_ptr(cmd_wr_ptr_q);
      end
      if (write_pop) cmd_rd_ptr_q <= next_ptr(cmd_rd_ptr_q);

      // Retire the current AHB write data phase before recording a new
      // address phase.  This preserves the AHB address/data pipeline.
      if (write_push) write_capture_valid_q <= 1'b0;
      if (hready_o && ahb_transfer) begin
        if (int'(hsize_i) > MaxTransferSize) begin
          protocol_error_count_o <= protocol_error_count_o + 1'b1;
          read_error_phase_q <= 1;
        end else if (enable_i === 1'b0) begin
          protocol_error_count_o <= protocol_error_count_o + 1'b1;
          read_error_phase_q <= 1;
        end else if (hwrite_i) begin
          write_capture_valid_q <= 1'b1;
          write_capture_addr_q <= haddr_i;
          write_capture_size_q <= hsize_i;
          write_capture_prot_q <= hprot_i;
        end else begin
          read_wait_q <= 1'b1;
          read_ar_sent_q <= 1'b0;
          read_addr_q <= haddr_i;
          read_size_q <= hsize_i;
          read_prot_q <= hprot_i;
        end
      end

      // CommandDepth is the externally visible posted-write bound, not just
      // the local capture FIFO depth.  Without this gate a fast AW/W path
      // could drain the FIFO while delayed B responses accumulated beyond the
      // advertised limit, overcommitting a target with a smaller outstanding
      // budget than the ingress.
      if (!write_active_q && (cmd_count_q != 0) &&
          (write_outstanding_q < $clog2(IdCount + 1)'(CommandDepth)) &&
          !id_busy_q[next_id_q]) begin
        write_active_q <= 1'b1;
        write_aw_sent_q <= 1'b0;
        write_id_q <= next_id_q;
      end
      if (aw_fire) begin
        write_aw_sent_q <= 1'b1;
        id_busy_q[write_id_q] <= 1'b1;
        next_id_q <= next_id_q + 1'b1;
      end
      if (write_pop) begin
        write_active_q <= 1'b0;
        write_aw_sent_q <= 1'b0;
      end
      if (b_fire) begin
        if (!id_busy_q[b_id_i]) begin
          protocol_error_count_o <= protocol_error_count_o + 1'b1;
        end else begin
          id_busy_q[b_id_i] <= 1'b0;
        end
        if (b_resp_i != AXI_RESP_OKAY) begin
          posted_axi_error_count_o <= posted_axi_error_count_o + 1'b1;
          posted_axi_error_sticky_o <= 1'b1;
        end
      end
      unique case ({aw_fire, b_fire && id_busy_q[b_id_i]})
        2'b10: write_outstanding_q <= write_outstanding_q + 1'b1;
        2'b01: write_outstanding_q <= write_outstanding_q - 1'b1;
        default: ;
      endcase

      if (ar_fire) read_ar_sent_q <= 1'b1;
      if (r_valid_i && r_ready_o) begin
        if (r_id_i != ReadId || !r_last_i)
          protocol_error_count_o <= protocol_error_count_o + 1'b1;
        read_data_q <= r_data_i;
        if (r_resp_i != AXI_RESP_OKAY) begin
          axi_error_count_o <= axi_error_count_o + 1'b1;
          read_error_phase_q <= 1;
        end
        read_wait_q <= 1'b0;
        read_ar_sent_q <= 1'b0;
      end
      if (read_error_phase_q == 1) read_error_phase_q <= 2;
      else if (read_error_phase_q == 2) read_error_phase_q <= 0;
    end
  end

  assign idle_o = !write_capture_valid_q && (cmd_count_q == 0) && !write_active_q &&
                  (write_outstanding_q == 0) && !read_wait_q && (read_error_phase_q == 0);
  assign command_level_o = cmd_count_q;
  assign write_outstanding_o = write_outstanding_q;

`ifndef SYNTHESIS
  // Core safety properties.  They deliberately describe the posted profile,
  // not strict AHB error preservation: B errors may retire after HREADY.
  property p_command_level_bounded;
    @(posedge clk_i) disable iff (!rst_ni)
      cmd_count_q <= CmdCountWidth'(CommandDepth);
  endproperty
  assert property (p_command_level_bounded);

  property p_aw_uses_free_id;
    @(posedge clk_i) disable iff (!rst_ni)
      aw_valid_o |-> !id_busy_q[write_id_q];
  endproperty
  assert property (p_aw_uses_free_id);

  property p_write_outstanding_bounded;
    @(posedge clk_i) disable iff (!rst_ni)
      write_outstanding_q <= $clog2(IdCount + 1)'(CommandDepth);
  endproperty
  assert property (p_write_outstanding_bounded);

  property p_read_is_fenced;
    @(posedge clk_i) disable iff (!rst_ni)
      ar_valid_o |-> write_fence_clear;
  endproperty
  assert property (p_read_is_fenced);

  property p_posted_error_sticky;
    @(posedge clk_i) disable iff (!rst_ni || counter_clear_i)
      posted_axi_error_sticky_o |=> posted_axi_error_sticky_o;
  endproperty
  assert property (p_posted_error_sticky);
`endif
endmodule
