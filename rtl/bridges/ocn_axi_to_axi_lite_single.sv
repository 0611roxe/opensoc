// One-outstanding AXI4 to AXI4-Lite burst splitter for low-bandwidth targets.
// A supported AXI INCR burst is issued as ordered single-beat AXI-Lite
// accesses.  Writes return one B carrying the first non-OKAY downstream
// response; reads preserve the response of each translated AXI-Lite access.
module ocn_axi_to_axi_lite_single #(
  parameter int unsigned AddrWidth = 32,
  parameter int unsigned DataWidth = 32,
  parameter int unsigned IdWidth = 4,
  parameter bit EnforceBurstRange = 1'b0,
  parameter logic [AddrWidth-1:0] TargetStartAddr = '0,
  parameter logic [AddrWidth-1:0] TargetEndAddr = '1
) (
  input logic clk_i,
  input logic rst_ni,
  input logic counter_clear_i,
  AXI_BUS.Slave axi,
  AXI_LITE.Master axi_lite,
  output logic [31:0] input_transaction_count_o,
  output logic [31:0] input_beat_count_o,
  output logic [31:0] output_transaction_count_o,
  output logic [31:0] output_beat_count_o,
  output logic [31:0] bridge_wait_cycles_o,
  output logic [31:0] error_count_o,
  output logic [31:0] first_error_beat_o,
  output logic [31:0] recovery_max_cycles_o,
  output logic [31:0] bridge_outstanding_o,
  output logic [31:0] bridge_outstanding_hwm_o,
  output logic [31:0] bridge_outstanding_cycles_o,
  output logic overflow_sticky_o
);
  typedef enum logic [3:0] {Idle, WriteData, LiteWrite, LiteB, FullB,
                            LiteAr, LiteR, FullR} state_t;
  state_t state_q;
  logic [IdWidth-1:0] id_q;
  logic [AddrWidth-1:0] addr_q;
  logic [7:0] beats_q;
  logic [2:0] size_q;
  logic [DataWidth-1:0] wdata_q, rdata_q;
  logic [DataWidth/8-1:0] wstrb_q;
  logic [2:0] prot_q;
  logic write_error_q, read_error_q, aw_sent_q, w_sent_q;
  logic [7:0] beat_index_q;
  logic first_error_seen_q, recovery_active_q;
  logic [31:0] recovery_cycles_q;
  axi_pkg::resp_t write_resp_q, read_resp_q;
  localparam logic [2:0] MaxTransferSize = 3'($clog2(DataWidth/8));

  // One accepted AXI burst owns the bridge until its final upstream B/R
  // handshake.  Keep the live value truthful across a telemetry clear.
  assign bridge_outstanding_o = (state_q == Idle) ? 32'd0 : 32'd1;

  function automatic logic supported_burst(
    input logic [1:0] burst, input logic [2:0] size,
    input logic [AddrWidth-1:0] addr, input logic [7:0] len
  );
    logic [AddrWidth:0] offset;
    logic [AddrWidth:0] last_addr;
    logic attributes_supported;
    logic range_supported;
    // AXI-Lite has no AxSIZE.  Keep the bridge unambiguous by accepting only
    // full-width, aligned INCR transfers; byte enables remain in WSTRB.
    begin
      offset = '0;
      offset[7:0] = len;
      last_addr = {1'b0, addr} + (offset << size);
      attributes_supported = (burst == axi_pkg::BURST_INCR) && (size == MaxTransferSize) &&
                             ((addr & ((1 << size) - 1)) == '0);
      range_supported = !EnforceBurstRange ||
                        (({1'b0, addr} >= {1'b0, TargetStartAddr}) &&
                         (last_addr < {1'b0, TargetEndAddr}));
      supported_burst = attributes_supported && range_supported;
    end
  endfunction

  function automatic logic [31:0] saturating_add32(
    input logic [31:0] current,
    input logic [2:0] increment
  );
    logic [32:0] extended;
    begin
      extended = {1'b0, current} + increment;
      return extended[32] ? 32'hffff_ffff : extended[31:0];
    end
  endfunction

  task automatic record_first_error(input logic [7:0] beat_index);
    begin
      if (!first_error_seen_q) begin
        first_error_seen_q <= 1'b1;
        first_error_beat_o <= {24'b0, beat_index};
      end
      if (!recovery_active_q) begin
        recovery_active_q <= 1'b1;
        recovery_cycles_q <= '0;
      end
    end
  endtask

  always_comb begin
    axi.aw_ready = 1'b0;
    axi.w_ready = 1'b0;
    axi.ar_ready = 1'b0;
    axi.b_valid = 1'b0;
    axi.b_id = id_q;
    axi.b_resp = write_resp_q;
    axi.b_user = '0;
    axi.r_valid = 1'b0;
    axi.r_id = id_q;
    axi.r_data = rdata_q;
    axi.r_resp = read_resp_q;
    axi.r_last = (state_q == FullR) && (beats_q == 0);
    axi.r_user = '0;
    axi_lite.aw_addr = addr_q;
    axi_lite.aw_prot = prot_q;
    axi_lite.aw_valid = 1'b0;
    axi_lite.w_data = wdata_q;
    axi_lite.w_strb = wstrb_q;
    axi_lite.w_valid = 1'b0;
    axi_lite.b_ready = 1'b0;
    axi_lite.ar_addr = addr_q;
    axi_lite.ar_prot = prot_q;
    axi_lite.ar_valid = 1'b0;
    axi_lite.r_ready = 1'b0;
    unique case (state_q)
      Idle: begin
        if (axi.aw_valid) axi.aw_ready = 1'b1;
        else if (axi.ar_valid) axi.ar_ready = 1'b1;
      end
      WriteData: axi.w_ready = 1'b1;
      LiteWrite: begin
        axi_lite.aw_valid = !aw_sent_q;
        axi_lite.w_valid = !w_sent_q;
      end
      LiteB: axi_lite.b_ready = 1'b1;
      FullB: axi.b_valid = 1'b1;
      LiteAr: if (!read_error_q) axi_lite.ar_valid = 1'b1;
      LiteR: axi_lite.r_ready = 1'b1;
      FullR: axi.r_valid = 1'b1;
      default: ;
    endcase
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q <= Idle;
      id_q <= '0;
      addr_q <= '0;
      beats_q <= '0;
      size_q <= '0;
      wdata_q <= '0;
      wstrb_q <= '0;
      prot_q <= '0;
      rdata_q <= '0;
      write_error_q <= 1'b0;
      read_error_q <= 1'b0;
      aw_sent_q <= 1'b0;
      w_sent_q <= 1'b0;
      write_resp_q <= axi_pkg::RESP_OKAY;
      read_resp_q <= axi_pkg::RESP_OKAY;
      beat_index_q <= '0;
      first_error_seen_q <= 1'b0;
      recovery_active_q <= 1'b0;
      recovery_cycles_q <= '0;
      input_transaction_count_o <= '0;
      input_beat_count_o <= '0;
      output_transaction_count_o <= '0;
      output_beat_count_o <= '0;
      bridge_wait_cycles_o <= '0;
      error_count_o <= '0;
      first_error_beat_o <= '0;
      recovery_max_cycles_o <= '0;
      bridge_outstanding_hwm_o <= '0;
      bridge_outstanding_cycles_o <= '0;
      overflow_sticky_o <= 1'b0;
    end else begin
      if (counter_clear_i === 1'b1) begin
        input_transaction_count_o <= '0;
        input_beat_count_o <= '0;
        output_transaction_count_o <= '0;
        output_beat_count_o <= '0;
        bridge_wait_cycles_o <= '0;
        error_count_o <= '0;
        first_error_beat_o <= '0;
        recovery_max_cycles_o <= '0;
        bridge_outstanding_hwm_o <= (state_q == Idle) ? 32'd0 : 32'd1;
        bridge_outstanding_cycles_o <= '0;
        overflow_sticky_o <= 1'b0;
        if (recovery_active_q) recovery_cycles_q <= '0;
      end else begin
        if ((axi.aw_valid && axi.aw_ready) || (axi.ar_valid && axi.ar_ready))
          input_transaction_count_o <= saturating_add32(input_transaction_count_o, 3'd1);
        if ((axi.w_valid && axi.w_ready) || (axi.r_valid && axi.r_ready))
          input_beat_count_o <= saturating_add32(input_beat_count_o,
              3'((axi.w_valid && axi.w_ready ? 2'd1 : 2'd0) +
                 (axi.r_valid && axi.r_ready ? 2'd1 : 2'd0)));
        if ((state_q == LiteB && axi_lite.b_valid) || (state_q == LiteR && axi_lite.r_valid)) begin
          output_transaction_count_o <= saturating_add32(output_transaction_count_o, 3'd1);
          output_beat_count_o <= saturating_add32(output_beat_count_o, 3'd1);
        end
        if (((state_q == LiteWrite) &&
             ((axi_lite.aw_valid && !axi_lite.aw_ready) ||
              (axi_lite.w_valid && !axi_lite.w_ready))) ||
            ((state_q == LiteAr) && !read_error_q && !axi_lite.ar_ready) ||
            ((state_q == LiteB) && !axi_lite.b_valid) ||
            ((state_q == LiteR) && !axi_lite.r_valid))
          bridge_wait_cycles_o <= saturating_add32(bridge_wait_cycles_o, 3'd1);
        if (recovery_active_q)
          recovery_cycles_q <= saturating_add32(recovery_cycles_q, 3'd1);
        if (state_q != Idle) begin
          bridge_outstanding_hwm_o <= 32'd1;
          bridge_outstanding_cycles_o <= saturating_add32(bridge_outstanding_cycles_o, 3'd1);
        end else if ((axi.aw_valid && axi.aw_ready) || (axi.ar_valid && axi.ar_ready)) begin
          bridge_outstanding_hwm_o <= 32'd1;
        end
        if ((input_transaction_count_o == 32'hffff_ffff &&
             ((axi.aw_valid && axi.aw_ready) || (axi.ar_valid && axi.ar_ready))) ||
            (input_beat_count_o == 32'hffff_ffff &&
             ((axi.w_valid && axi.w_ready) || (axi.r_valid && axi.r_ready))) ||
            (output_transaction_count_o == 32'hffff_ffff &&
             ((state_q == LiteB && axi_lite.b_valid) || (state_q == LiteR && axi_lite.r_valid))) ||
            (bridge_wait_cycles_o == 32'hffff_ffff &&
             (((state_q == LiteB) && !axi_lite.b_valid) || ((state_q == LiteR) && !axi_lite.r_valid))) ||
            (bridge_outstanding_cycles_o == 32'hffff_ffff && state_q != Idle))
          overflow_sticky_o <= 1'b1;
      end
      unique case (state_q)
        Idle: if (axi.aw_valid && axi.aw_ready) begin
          id_q <= axi.aw_id;
          addr_q <= axi.aw_addr;
          beats_q <= axi.aw_len;
          size_q <= axi.aw_size;
          prot_q <= axi.aw_prot;
          write_error_q <= !supported_burst(axi.aw_burst, axi.aw_size, axi.aw_addr, axi.aw_len) ||
                           (axi.aw_atop != '0);
          write_resp_q <= (!supported_burst(axi.aw_burst, axi.aw_size, axi.aw_addr, axi.aw_len) ||
                           (axi.aw_atop != '0)) ? axi_pkg::RESP_SLVERR : axi_pkg::RESP_OKAY;
          beat_index_q <= '0;
          first_error_seen_q <= 1'b0;
          if (!supported_burst(axi.aw_burst, axi.aw_size, axi.aw_addr, axi.aw_len) ||
              (axi.aw_atop != '0)) begin
            first_error_seen_q <= 1'b1;
            if (counter_clear_i !== 1'b1) begin
              error_count_o <= saturating_add32(error_count_o, 3'd1);
              first_error_beat_o <= '0;
              recovery_active_q <= 1'b1;
              recovery_cycles_q <= '0;
            end
          end
          state_q <= WriteData;
        end else if (axi.ar_valid && axi.ar_ready) begin
          id_q <= axi.ar_id;
          addr_q <= axi.ar_addr;
          beats_q <= axi.ar_len;
          size_q <= axi.ar_size;
          prot_q <= axi.ar_prot;
          read_error_q <= !supported_burst(axi.ar_burst, axi.ar_size, axi.ar_addr, axi.ar_len);
          read_resp_q <= !supported_burst(axi.ar_burst, axi.ar_size, axi.ar_addr, axi.ar_len) ?
                         axi_pkg::RESP_SLVERR : axi_pkg::RESP_OKAY;
          rdata_q <= '0;
          beat_index_q <= '0;
          first_error_seen_q <= 1'b0;
          if (!supported_burst(axi.ar_burst, axi.ar_size, axi.ar_addr, axi.ar_len)) begin
            first_error_seen_q <= 1'b1;
            if (counter_clear_i !== 1'b1) begin
              error_count_o <= saturating_add32(error_count_o, 3'd1);
              first_error_beat_o <= '0;
              recovery_active_q <= 1'b1;
              recovery_cycles_q <= '0;
            end
          end
          state_q <= LiteAr;
        end
        WriteData: if (axi.w_valid && axi.w_ready) begin
          // This diagnoses malformed WLAST locally.  In a full system where
          // an AXI xbar precedes this adapter, missing/late WLAST remains a
          // master-side protocol violation: the xbar may retain the write
          // transaction and software must isolate or reset that master.
          if (write_error_q || (axi.w_last != (beats_q == 0))) begin
            write_error_q <= 1'b1;
            write_resp_q <= axi_pkg::RESP_SLVERR;
            if (!write_error_q && counter_clear_i !== 1'b1) begin
              error_count_o <= saturating_add32(error_count_o, 3'd1);
              record_first_error(beat_index_q);
            end
            if (axi.w_last || (beats_q == 0)) state_q <= FullB;
            else begin
              beats_q <= beats_q - 1'b1;
              beat_index_q <= beat_index_q + 1'b1;
            end
          end else begin
            wdata_q <= axi.w_data;
            wstrb_q <= axi.w_strb;
            aw_sent_q <= 1'b0;
            w_sent_q <= 1'b0;
            state_q <= LiteWrite;
          end
        end
        LiteWrite: begin
          if (axi_lite.aw_valid && axi_lite.aw_ready) aw_sent_q <= 1'b1;
          if (axi_lite.w_valid && axi_lite.w_ready) w_sent_q <= 1'b1;
          if ((aw_sent_q || (axi_lite.aw_valid && axi_lite.aw_ready)) &&
              (w_sent_q || (axi_lite.w_valid && axi_lite.w_ready))) state_q <= LiteB;
        end
        LiteB: if (axi_lite.b_valid) begin
          // First downstream error in burst order wins the aggregate AXI B.
          if ((counter_clear_i !== 1'b1) && (write_resp_q == axi_pkg::RESP_OKAY) &&
              (axi_lite.b_resp != axi_pkg::RESP_OKAY)) begin
            write_resp_q <= axi_lite.b_resp;
            error_count_o <= saturating_add32(error_count_o, 3'd1);
            record_first_error(beat_index_q);
          end
          if (beats_q == 0) state_q <= FullB;
          else begin
            addr_q <= addr_q + (1 << size_q);
            beats_q <= beats_q - 1'b1;
            beat_index_q <= beat_index_q + 1'b1;
            state_q <= WriteData;
          end
        end
        FullB: if (axi.b_ready) begin
          if (recovery_active_q) begin
            if ((counter_clear_i !== 1'b1) && (recovery_cycles_q > recovery_max_cycles_o))
              recovery_max_cycles_o <= recovery_cycles_q;
            recovery_active_q <= 1'b0;
          end
          state_q <= Idle;
        end
        LiteAr: if (read_error_q) begin
          state_q <= FullR;
        end else if (axi_lite.ar_ready) begin
          state_q <= LiteR;
        end
        LiteR: if (axi_lite.r_valid) begin
          rdata_q <= axi_lite.r_data;
          read_resp_q <= axi_lite.r_resp;
          if (axi_lite.r_resp != axi_pkg::RESP_OKAY && !first_error_seen_q &&
              counter_clear_i !== 1'b1) begin
            error_count_o <= saturating_add32(error_count_o, 3'd1);
            record_first_error(beat_index_q);
          end
          state_q <= FullR;
        end
        FullR: if (axi.r_ready) begin
          if (beats_q == 0) begin
            if (recovery_active_q) begin
              if ((counter_clear_i !== 1'b1) && (recovery_cycles_q > recovery_max_cycles_o))
                recovery_max_cycles_o <= recovery_cycles_q;
              recovery_active_q <= 1'b0;
            end
            state_q <= Idle;
          end
          else begin
            addr_q <= addr_q + (1 << size_q);
            beats_q <= beats_q - 1'b1;
            beat_index_q <= beat_index_q + 1'b1;
            state_q <= LiteAr;
          end
        end
        default: state_q <= Idle;
      endcase
    end
  end
endmodule
