`timescale 1ns/1ps

// Small deterministic AXI4 memory target used to validate protocol ingress
// adapters.  It accepts one read and one write burst at a time, applies byte
// strobes, may insert deterministic channel stalls, and records whether the
// adapter actually emitted a multi-beat AXI request.
module ocn_tb_axi_burst_memory #(
  parameter int unsigned MemWords = 2048,
  parameter int unsigned StallCycles = 0,
  parameter logic [31:0] ErrorAddressMask = 32'h0000_1000,
  parameter string InitFile = "",
  // Optional malformed responder mode used by the generated-provider fast
  // boundary layer.  0 is normal, 1 uses the force input, 2 delays
  // RLAST to one extra beat, and 3 emits a second RLAST after the legal beat.
  parameter logic [1:0] RLastFaultMode = 2'd0
) (
  input logic clk_i,
  input logic rst_ni,
  AXI_BUS.Slave axi,
  output logic [7:0] last_aw_len_o,
  output logic [7:0] last_ar_len_o,
  output logic [3:0] last_aw_cache_o,
  output logic [2:0] last_aw_prot_o,
  output logic [3:0] last_ar_cache_o,
  output logic [2:0] last_ar_prot_o,
  output int unsigned write_burst_count_o,
  output int unsigned read_burst_count_o,
  output int unsigned write_beat_count_o,
  output int unsigned read_beat_count_o,
  input logic error_enable_i,
  input logic [31:0] error_address_i,
  input logic [31:0] error_address_mask_i,
  input logic stall_override_enable_i,
  input logic [8:0] stall_cycles_i,
  input logic wait_enable_i,
  input logic [31:0] wait_address_i,
  input logic [31:0] wait_address_mask_i,
  input logic [8:0] wait_cycles_i,
  input logic b_delay_enable_i,
  input logic [8:0] b_delay_cycles_i,
  input logic force_b_id_enable_i,
  input logic [axi.AXI_ID_WIDTH-1:0] force_b_id_i,
  input logic force_r_last_enable_i,
  input logic force_r_last_value_i,
  input logic force_r_id_enable_i,
  input logic [axi.AXI_ID_WIDTH-1:0] force_r_id_i,
  input logic random_wait_enable_i,
  input logic [31:0] random_wait_seed_i,
  input logic [1:0] random_wait_mode_i,
  // Optional runtime override used by the generated-fabric protocol cross.
  // Existing users leave this port unconnected and retain the parameter mode.
  input logic [1:0] rlast_fault_mode_i
);
  localparam int unsigned DataWidth = axi.AXI_DATA_WIDTH;
  localparam int unsigned StrbWidth = DataWidth / 8;
  localparam int unsigned ByteOffsetWidth = $clog2(StrbWidth);
  logic [DataWidth-1:0] memory [0:MemWords-1];
  logic aw_pending_q;
  logic [axi.AXI_ADDR_WIDTH-1:0] aw_addr_q;
  logic [7:0] aw_len_q;
  logic [2:0] aw_size_q;
  logic [1:0] aw_burst_q;
  logic [axi.AXI_ID_WIDTH-1:0] aw_id_q;
  logic [8:0] write_beat_q;
  logic write_error_q;
  logic [31:0] write_stall_q;
  logic b_pending_q;
  logic [axi.AXI_ID_WIDTH-1:0] b_pending_id_q;
  logic [1:0] b_pending_resp_q;
  logic [31:0] b_delay_q;

  logic ar_pending_q;
  logic [axi.AXI_ADDR_WIDTH-1:0] ar_addr_q;
  logic [7:0] ar_len_q;
  logic [2:0] ar_size_q;
  logic [1:0] ar_burst_q;
  logic [axi.AXI_ID_WIDTH-1:0] ar_id_q;
  logic [8:0] read_beat_q;
  logic [31:0] read_stall_q;
  logic [31:0] random_state_q;

  function automatic logic [31:0] beat_address(
    input logic [31:0] base,
    input logic [7:0] len,
    input logic [2:0] size,
    input logic [1:0] burst,
    input int unsigned beat
  );
    int unsigned bytes;
    int unsigned wrap_bytes;
    logic [31:0] incremented;
    begin
      bytes = 1 << size;
      incremented = base + beat * bytes;
      if (burst == axi_pkg::BURST_WRAP) begin
        wrap_bytes = (len + 1) * bytes;
        return (base & ~(wrap_bytes - 1)) | (incremented & (wrap_bytes - 1));
      end
      return incremented;
    end
  endfunction

  function automatic logic [DataWidth-1:0] merged_data(
    input logic [DataWidth-1:0] original,
    input logic [DataWidth-1:0] data,
    input logic [StrbWidth-1:0] strb
  );
    logic [DataWidth-1:0] result;
    begin
      result = original;
      for (int byte_index = 0; byte_index < StrbWidth; byte_index++) begin
        if (strb[byte_index]) result[byte_index*8 +: 8] = data[byte_index*8 +: 8];
      end
      return result;
    end
  endfunction

  function automatic logic address_is_error(input logic [31:0] address);
    if (error_enable_i === 1'b1)
      return (address & error_address_mask_i) ==
             (error_address_i & error_address_mask_i);
    return |(address & ErrorAddressMask);
  endfunction

  function automatic int unsigned effective_stall_cycles;
    if (stall_override_enable_i === 1'b1) return int'(stall_cycles_i);
    return StallCycles;
  endfunction

  function automatic int unsigned effective_b_delay_cycles;
    if (b_delay_enable_i === 1'b1) return int'(b_delay_cycles_i);
    return 0;
  endfunction

  function automatic logic effective_r_last(input int unsigned beat,
                                             input logic [7:0] length);
    begin
      case (effective_rlast_mode())
        2'd2: effective_r_last = beat > length;
        2'd3: effective_r_last = beat >= length;
        default: effective_r_last = (force_r_last_enable_i === 1'b1) ?
                                     force_r_last_value_i : (beat == length);
      endcase
    end
  endfunction

  function automatic logic [1:0] effective_rlast_mode();
    // Unconnected inputs read as Z/X.  Treat that as the compile-
    // time parameter so adding the optional port cannot perturb old tests.
    if (^rlast_fault_mode_i === 1'bx)
      return RLastFaultMode;
    return rlast_fault_mode_i;
  endfunction

  function automatic logic address_has_forced_wait(input logic [31:0] address);
    return (wait_enable_i === 1'b1) &&
           ((address & wait_address_mask_i) == (wait_address_i & wait_address_mask_i));
  endfunction

  function automatic logic [31:0] next_lfsr(input logic [31:0] state);
    logic feedback;
    begin
      if (state == '0) return 32'h1;
      feedback = state[31] ^ state[21] ^ state[1] ^ state[0];
      return {state[30:0], feedback};
    end
  endfunction

  function automatic int unsigned random_wait_cycles(input logic [31:0] state);
    case (random_wait_mode_i)
      2'd0: return 0;
      2'd1: return int'(state[1:0]);
      2'd2: return int'(state[3:0]);
      // Long-running QoS stress needs a realistic sparse tail rather than a
      // fixed average 15-cycle wait on every burst beat. The directed matrix
      // covers each fixed delay; mode 3 exercises the same 0/1/8/32 values
      // at deterministic LFSR-selected boundaries.
      default: begin
        if (state[5:0] == 0) return 32;
        if (state[5:0] == 1) return 8;
        if (state[5:0] == 2) return 1;
        return 0;
      end
    endcase
  endfunction

  function automatic int unsigned stall_for_address(input logic [31:0] address);
    if (address_has_forced_wait(address)) return int'(wait_cycles_i);
    if (random_wait_enable_i === 1'b1) return random_wait_cycles(random_state_q);
    return effective_stall_cycles();
  endfunction

  // Ready must reflect the current transaction state combinationally.  A
  // registered AWREADY remains asserted for one cycle after an AW handshake,
  // which can accept a second address and overwrite this intentionally
  // single-write-context model under multi-master target contention.
  always_comb begin
    axi.aw_ready = !aw_pending_q && !axi.b_valid && !b_pending_q && (write_stall_q == 0);
    axi.w_ready = aw_pending_q && !axi.b_valid && (write_stall_q == 0);
    axi.ar_ready = !ar_pending_q && !axi.r_valid && (read_stall_q == 0);
  end

  initial begin
    for (int unsigned word = 0; word < MemWords; word++) memory[word] = '0;
    if (InitFile != "") $readmemh(InitFile, memory);
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    logic [31:0] current_write_address;
    logic [31:0] next_write_address;
    logic [31:0] current_read_address;
    logic [31:0] next_read_address;
    logic current_write_error;
    if (!rst_ni) begin
      aw_pending_q <= 1'b0;
      aw_addr_q <= '0;
      aw_len_q <= '0;
      aw_size_q <= '0;
      aw_burst_q <= axi_pkg::BURST_INCR;
      aw_id_q <= '0;
      write_beat_q <= '0;
      write_error_q <= 1'b0;
      write_stall_q <= '0;
      b_pending_q <= 1'b0;
      b_pending_id_q <= '0;
      b_pending_resp_q <= axi_pkg::RESP_OKAY;
      b_delay_q <= '0;
      ar_pending_q <= 1'b0;
      ar_addr_q <= '0;
      ar_len_q <= '0;
      ar_size_q <= '0;
      ar_burst_q <= axi_pkg::BURST_INCR;
      ar_id_q <= '0;
      read_beat_q <= '0;
      read_stall_q <= '0;
      random_state_q <= (random_wait_seed_i == '0) ? 32'h1 : random_wait_seed_i;
      axi.b_valid <= 1'b0;
      axi.b_id <= '0;
      axi.b_resp <= axi_pkg::RESP_OKAY;
      axi.b_user <= '0;
      axi.r_valid <= 1'b0;
      axi.r_id <= '0;
      axi.r_data <= '0;
      axi.r_resp <= axi_pkg::RESP_OKAY;
      axi.r_last <= 1'b0;
      axi.r_user <= '0;
      last_aw_len_o <= '0;
      last_ar_len_o <= '0;
      last_aw_cache_o <= '0;
      last_aw_prot_o <= '0;
      last_ar_cache_o <= '0;
      last_ar_prot_o <= '0;
      write_burst_count_o <= 0;
      read_burst_count_o <= 0;
      write_beat_count_o <= 0;
      read_beat_count_o <= 0;
    end else begin
      if (write_stall_q != 0) write_stall_q <= write_stall_q - 1'b1;
      if (read_stall_q != 0) read_stall_q <= read_stall_q - 1'b1;
      if (b_pending_q) begin
        if (b_delay_q != 0) begin
          b_delay_q <= b_delay_q - 1'b1;
        end else begin
          axi.b_valid <= 1'b1;
          axi.b_id <= b_pending_id_q;
          axi.b_resp <= b_pending_resp_q;
          axi.b_user <= '0;
          b_pending_q <= 1'b0;
        end
      end

      if (axi.aw_valid && axi.aw_ready) begin
        aw_pending_q <= 1'b1;
        aw_addr_q <= axi.aw_addr;
        aw_len_q <= axi.aw_len;
        aw_size_q <= axi.aw_size;
        aw_burst_q <= axi.aw_burst;
        aw_id_q <= axi.aw_id;
        write_beat_q <= '0;
        write_error_q <= 1'b0;
        last_aw_len_o <= axi.aw_len;
        last_aw_cache_o <= axi.aw_cache;
        last_aw_prot_o <= axi.aw_prot;
        write_burst_count_o <= write_burst_count_o + 1'b1;
        write_stall_q <= stall_for_address(axi.aw_addr);
        if (random_wait_enable_i === 1'b1) random_state_q <= next_lfsr(random_state_q);
      end

      if (axi.w_valid && axi.w_ready) begin
        current_write_address = beat_address(aw_addr_q, aw_len_q, aw_size_q,
                                             aw_burst_q, write_beat_q);
        current_write_error = address_is_error(current_write_address);
        if (!current_write_error)
          memory[current_write_address[$clog2(MemWords)+ByteOffsetWidth-1:ByteOffsetWidth]] <=
            merged_data(memory[current_write_address[$clog2(MemWords)+ByteOffsetWidth-1:ByteOffsetWidth]],
                        axi.w_data, axi.w_strb);
        write_beat_count_o <= write_beat_count_o + 1'b1;
        write_error_q <= write_error_q || current_write_error;
        if (write_beat_q == aw_len_q) begin
          if (!axi.w_last) $fatal(1, "AXI write burst missing WLAST");
          aw_pending_q <= 1'b0;
          if (effective_b_delay_cycles() == 0) begin
            axi.b_valid <= 1'b1;
            axi.b_id <= (force_b_id_enable_i === 1'b1) ? force_b_id_i : aw_id_q;
            axi.b_resp <= (write_error_q || current_write_error) ?
                          axi_pkg::RESP_SLVERR : axi_pkg::RESP_OKAY;
            axi.b_user <= '0;
          end else begin
            b_pending_q <= 1'b1;
            b_pending_id_q <= (force_b_id_enable_i === 1'b1) ? force_b_id_i : aw_id_q;
            b_pending_resp_q <= (write_error_q || current_write_error) ?
                                axi_pkg::RESP_SLVERR : axi_pkg::RESP_OKAY;
            b_delay_q <= effective_b_delay_cycles();
          end
        end else begin
          if (axi.w_last) $fatal(1, "AXI write burst has early WLAST");
          next_write_address = beat_address(aw_addr_q, aw_len_q, aw_size_q,
                                            aw_burst_q, write_beat_q + 1'b1);
          write_stall_q <= stall_for_address(next_write_address);
          if (random_wait_enable_i === 1'b1) random_state_q <= next_lfsr(random_state_q);
          write_beat_q <= write_beat_q + 1'b1;
        end
      end

      if (axi.b_valid && axi.b_ready) axi.b_valid <= 1'b0;

      if (axi.ar_valid && axi.ar_ready) begin
        ar_pending_q <= 1'b1;
        ar_addr_q <= axi.ar_addr;
        ar_len_q <= axi.ar_len;
        ar_size_q <= axi.ar_size;
        ar_burst_q <= axi.ar_burst;
        ar_id_q <= axi.ar_id;
        read_beat_q <= '0;
        last_ar_len_o <= axi.ar_len;
        last_ar_cache_o <= axi.ar_cache;
        last_ar_prot_o <= axi.ar_prot;
        read_burst_count_o <= read_burst_count_o + 1'b1;
        read_stall_q <= stall_for_address(axi.ar_addr);
        if (random_wait_enable_i === 1'b1) random_state_q <= next_lfsr(random_state_q);
      end

      if (ar_pending_q && !axi.r_valid && read_stall_q == 0) begin
        current_read_address = beat_address(ar_addr_q, ar_len_q, ar_size_q,
                                            ar_burst_q, read_beat_q);
        axi.r_valid <= 1'b1;
        axi.r_id <= (force_r_id_enable_i === 1'b1) ? force_r_id_i : ar_id_q;
        axi.r_data <= memory[current_read_address[$clog2(MemWords)+ByteOffsetWidth-1:ByteOffsetWidth]];
        axi.r_resp <= address_is_error(current_read_address) ?
                      axi_pkg::RESP_SLVERR : axi_pkg::RESP_OKAY;
        axi.r_last <= effective_r_last(read_beat_q, ar_len_q);
        axi.r_user <= '0;
      end

      if (axi.r_valid && axi.r_ready) begin
        read_beat_count_o <= read_beat_count_o + 1'b1;
        axi.r_valid <= 1'b0;
        if (read_beat_q == ar_len_q) begin
          if ((effective_rlast_mode() == 2'd2) || (effective_rlast_mode() == 2'd3)) begin
            // Keep the responder alive for one deliberately extra beat.  The
            // AXI downsizer must retire the declared burst and stop ready
            // before this beat can reach the source-side master.  The
            // response-stall dimension applies to the legal declared burst;
            // release the deliberately illegal tail immediately so it tests
            // drain/isolation rather than multiplying every long-stall case
            // by another artificial 256-cycle wait.
            read_beat_q <= read_beat_q + 1'b1;
            read_stall_q <= '0;
            if (random_wait_enable_i === 1'b1) random_state_q <= next_lfsr(random_state_q);
          end else begin
            ar_pending_q <= 1'b0;
          end
        end else if (((effective_rlast_mode() == 2'd2) || (effective_rlast_mode() == 2'd3)) &&
                     (read_beat_q > ar_len_q)) begin
          ar_pending_q <= 1'b0;
        end else begin
          next_read_address = beat_address(ar_addr_q, ar_len_q, ar_size_q,
                                           ar_burst_q, read_beat_q + 1'b1);
          read_beat_q <= read_beat_q + 1'b1;
          read_stall_q <= stall_for_address(next_read_address);
          if (random_wait_enable_i === 1'b1) random_state_q <= next_lfsr(random_state_q);
        end
      end
    end
  end
endmodule
