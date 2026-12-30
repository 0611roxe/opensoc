// OCN-owned 64-to-32 AXI profile.  A single accepted AXI transaction is
// expanded into one 32-bit INCR burst, with its B response aggregated and two
// 32-bit R beats reconstructed into each upstream 64-bit R beat.  The profile
// deliberately rejects WRAP/FIXED, unaligned 64-bit accesses and transactions
// longer than 128 beats: a doubled AXI burst cannot exceed AXI4's 256-beat
// limit.  Longer requests are the responsibility of the upstream burst
// splitter in the P4 target chain.
module ocn_axi_width_downsizer_64_to_32 #(
  parameter int unsigned AddrWidth = 32,
  parameter int unsigned IdWidth = 7,
  parameter int unsigned UserWidth = 1,
  parameter int unsigned MaxReads = 4,
  // Some legacy AXI64 wrappers sample a narrow read from a fixed lane.  Mirror
  // the valid 32-bit word into both lanes for those wrappers only.
  parameter bit NarrowReadDuplicateLanes = 1'b0
) (
  input logic clk_i,
  input logic rst_ni,
  AXI_BUS.Slave axi64,
  AXI_BUS.Master axi32
);
  typedef enum logic [3:0] {
    Idle, DownAw, WideW, DownWLow, DownWHigh, DownB, UpB,
    DownAr, DownRLow, DownRHigh, UpR, LocalWriteDrain, LocalB, LocalR
  } state_t;
  state_t state_q;
  logic [IdWidth-1:0] id_q;
  logic [AddrWidth-1:0] addr_q;
  logic [7:0] wide_len_q;
  logic [7:0] wide_beat_q;
  logic [2:0] prot_q;
  // A 64-bit beat expands only for an 8-byte transfer.  AXI byte, halfword,
  // and word requests retain their original geometry downstream.
  logic narrow_q;
  logic [2:0] size_q;
  logic [63:0] wide_wdata_q;
  logic [7:0] wide_wstrb_q;
  logic [31:0] low_rdata_q;
  logic [31:0] high_rdata_q;
  axi_pkg::resp_t low_rresp_q;
  axi_pkg::resp_t resp_q;

  function automatic logic supported(input logic [1:0] burst,
                                     input logic [2:0] size,
                                     input logic [AddrWidth-1:0] addr,
                                     input logic [7:0] len);
    supported = (burst == axi_pkg::BURST_INCR) && (size <= 3'd3) &&
                ((addr & ((1 << size) - 1)) == '0) &&
                ((size != 3'd3) || (len <= 8'd127));
  endfunction

  function automatic logic upper_lane;
    logic [AddrWidth-1:0] beat_addr;
    begin
      beat_addr = addr_q + (AddrWidth'(wide_beat_q) << size_q);
      upper_lane = beat_addr[2];
    end
  endfunction

  always_comb begin
    axi64.aw_ready = 1'b0;
    axi64.w_ready = 1'b0;
    axi64.b_valid = 1'b0;
    axi64.b_id = id_q;
    axi64.b_resp = resp_q;
    axi64.b_user = '0;
    axi64.ar_ready = 1'b0;
    axi64.r_valid = 1'b0;
    axi64.r_id = id_q;
    axi64.r_data = (state_q == LocalR) ? '0 :
                   (narrow_q ? (NarrowReadDuplicateLanes ? {low_rdata_q, low_rdata_q} :
                                (upper_lane() ? {low_rdata_q, 32'b0} : {32'b0, low_rdata_q})) :
                    {high_rdata_q, low_rdata_q});
    axi64.r_resp = resp_q;
    axi64.r_last = (wide_beat_q == wide_len_q);
    axi64.r_user = '0;

    axi32.aw_id = id_q;
    axi32.aw_addr = addr_q;
    axi32.aw_len = narrow_q ? wide_len_q : {wide_len_q[6:0], 1'b1};
    axi32.aw_size = narrow_q ? size_q : 3'd2;
    axi32.aw_burst = axi_pkg::BURST_INCR;
    axi32.aw_lock = 1'b0;
    axi32.aw_cache = '0;
    axi32.aw_prot = prot_q;
    axi32.aw_qos = '0;
    axi32.aw_region = '0;
    axi32.aw_atop = '0;
    axi32.aw_user = '0;
    axi32.aw_valid = 1'b0;
    axi32.w_data = (narrow_q && upper_lane()) ? wide_wdata_q[63:32] : wide_wdata_q[31:0];
    axi32.w_strb = (narrow_q && upper_lane()) ? wide_wstrb_q[7:4] : wide_wstrb_q[3:0];
    axi32.w_last = narrow_q && (wide_beat_q == wide_len_q);
    axi32.w_user = '0;
    axi32.w_valid = 1'b0;
    axi32.b_ready = 1'b0;
    axi32.ar_id = id_q;
    axi32.ar_addr = addr_q;
    axi32.ar_len = narrow_q ? wide_len_q : {wide_len_q[6:0], 1'b1};
    axi32.ar_size = narrow_q ? size_q : 3'd2;
    axi32.ar_burst = axi_pkg::BURST_INCR;
    axi32.ar_lock = 1'b0;
    axi32.ar_cache = '0;
    axi32.ar_prot = prot_q;
    axi32.ar_qos = '0;
    axi32.ar_region = '0;
    axi32.ar_user = '0;
    axi32.ar_valid = 1'b0;
    axi32.r_ready = 1'b0;

    unique case (state_q)
      Idle: begin
        axi32.r_ready = 1'b1;
        // Advertise an idle command slot before VALID arrives.  Gating READY
        // on the corresponding VALID creates a loop with the upstream burst
        // splitter: the splitter waits for READY before emitting VALID, while
        // this adapter waits for VALID before emitting READY.  AW has priority
        // when both channels are presented in the same cycle.
        axi64.aw_ready = 1'b1;
        if (!axi64.aw_valid) axi64.ar_ready = 1'b1;
      end
      DownAw: axi32.aw_valid = 1'b1;
      WideW, LocalWriteDrain: axi64.w_ready = 1'b1;
      DownWLow: axi32.w_valid = 1'b1;
      DownWHigh: begin
        axi32.w_data = wide_wdata_q[63:32];
        axi32.w_strb = wide_wstrb_q[7:4];
        axi32.w_last = (wide_beat_q == wide_len_q);
        axi32.w_valid = 1'b1;
      end
      DownB: axi32.b_ready = 1'b1;
      UpB, LocalB: axi64.b_valid = 1'b1;
      DownAr: axi32.ar_valid = 1'b1;
      DownRLow, DownRHigh: axi32.r_ready = 1'b1;
      UpR, LocalR: axi64.r_valid = 1'b1;
      default: ;
    endcase
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q <= Idle;
      id_q <= '0;
      addr_q <= '0;
      wide_len_q <= '0;
      wide_beat_q <= '0;
      prot_q <= '0;
      narrow_q <= 1'b0;
      size_q <= '0;
      wide_wdata_q <= '0;
      wide_wstrb_q <= '0;
      low_rdata_q <= '0;
      high_rdata_q <= '0;
      low_rresp_q <= axi_pkg::RESP_OKAY;
      resp_q <= axi_pkg::RESP_OKAY;
    end else begin
      unique case (state_q)
        Idle: begin
          if (axi64.aw_valid && axi64.aw_ready) begin
            id_q <= axi64.aw_id;
            addr_q <= axi64.aw_addr;
            wide_len_q <= axi64.aw_len;
            wide_beat_q <= '0;
            prot_q <= axi64.aw_prot;
            narrow_q <= axi64.aw_size != 3'd3;
            size_q <= axi64.aw_size;
            resp_q <= supported(axi64.aw_burst, axi64.aw_size, axi64.aw_addr, axi64.aw_len) ?
                      axi_pkg::RESP_OKAY : axi_pkg::RESP_SLVERR;
            state_q <= supported(axi64.aw_burst, axi64.aw_size, axi64.aw_addr, axi64.aw_len) ?
                       DownAw : LocalWriteDrain;
          end else if (axi64.ar_valid && axi64.ar_ready) begin
            id_q <= axi64.ar_id;
            addr_q <= axi64.ar_addr;
            wide_len_q <= axi64.ar_len;
            wide_beat_q <= '0;
            prot_q <= axi64.ar_prot;
            narrow_q <= axi64.ar_size != 3'd3;
            size_q <= axi64.ar_size;
            resp_q <= supported(axi64.ar_burst, axi64.ar_size, axi64.ar_addr, axi64.ar_len) ?
                      axi_pkg::RESP_OKAY : axi_pkg::RESP_SLVERR;
            state_q <= supported(axi64.ar_burst, axi64.ar_size, axi64.ar_addr, axi64.ar_len) ?
                       DownAr : LocalR;
          end
        end
        DownAw: if (axi32.aw_valid && axi32.aw_ready) state_q <= WideW;
        WideW: if (axi64.w_valid && axi64.w_ready) begin
          wide_wdata_q <= axi64.w_data;
          wide_wstrb_q <= axi64.w_strb;
          if (axi64.w_last != (wide_beat_q == wide_len_q)) resp_q <= axi_pkg::RESP_SLVERR;
          state_q <= DownWLow;
        end
        DownWLow: if (axi32.w_valid && axi32.w_ready) begin
          if (narrow_q) begin
            if (wide_beat_q == wide_len_q) state_q <= DownB;
            else begin
              wide_beat_q <= wide_beat_q + 1'b1;
              state_q <= WideW;
            end
          end else state_q <= DownWHigh;
        end
        DownWHigh: if (axi32.w_valid && axi32.w_ready) begin
          if (wide_beat_q == wide_len_q) state_q <= DownB;
          else begin
            wide_beat_q <= wide_beat_q + 1'b1;
            state_q <= WideW;
          end
        end
        DownB: if (axi32.b_valid && axi32.b_ready) begin
          if (axi32.b_id != id_q || axi32.b_resp != axi_pkg::RESP_OKAY)
            resp_q <= (axi32.b_id != id_q) ? axi_pkg::RESP_SLVERR : axi32.b_resp;
          state_q <= UpB;
        end
        UpB, LocalB: if (axi64.b_ready) state_q <= Idle;
        LocalWriteDrain: if (axi64.w_valid && axi64.w_ready) begin
          if (wide_beat_q == wide_len_q || axi64.w_last) state_q <= LocalB;
          else wide_beat_q <= wide_beat_q + 1'b1;
        end
        DownAr: if (axi32.ar_valid && axi32.ar_ready) state_q <= DownRLow;
        DownRLow: if (axi32.r_valid && axi32.r_ready) begin
          low_rdata_q <= axi32.r_data;
          low_rresp_q <= (axi32.r_id == id_q) ? axi32.r_resp : axi_pkg::RESP_SLVERR;
          if (narrow_q) begin
            resp_q <= (axi32.r_id == id_q) ? axi32.r_resp : axi_pkg::RESP_SLVERR;
            state_q <= UpR;
          end else state_q <= DownRHigh;
        end
        DownRHigh: if (axi32.r_valid && axi32.r_ready) begin
          high_rdata_q <= axi32.r_data;
          resp_q <= (low_rresp_q != axi_pkg::RESP_OKAY) ? low_rresp_q :
                    ((axi32.r_id == id_q) ? axi32.r_resp : axi_pkg::RESP_SLVERR);
          state_q <= UpR;
        end
        UpR: if (axi64.r_ready) begin
          if (wide_beat_q == wide_len_q) state_q <= Idle;
          else begin
            wide_beat_q <= wide_beat_q + 1'b1;
            state_q <= DownRLow;
          end
        end
        LocalR: if (axi64.r_ready) begin
          if (wide_beat_q == wide_len_q) state_q <= Idle;
          else wide_beat_q <= wide_beat_q + 1'b1;
        end
        default: state_q <= Idle;
      endcase
    end
  end
endmodule

// The reverse profile is required when a 32-bit AHB or AXI ingress joins a
// 64-bit OCN fabric.  It retains 32-bit AXI narrow-transfer semantics on the
// 64-bit wire, rather than coalescing adjacent requests.  This keeps AHB
// completion and error ordering exact; a performance-oriented coalescer may
// be inserted before it later without changing the fabric-facing contract.
module ocn_axi_width_upsizer_32_to_64 #(
  parameter int unsigned AddrWidth = 32,
  parameter int unsigned IdWidth = 5,
  parameter int unsigned UserWidth = 1,
  parameter int unsigned MaxReads = 4
) (
  input logic clk_i,
  input logic rst_ni,
  AXI_BUS.Slave axi32,
  AXI_BUS.Master axi64
);
  typedef enum logic [3:0] {Idle, DownAw, DownW, DownB, DownAr, DownR,
                            LocalWriteDrain, LocalB, LocalR} state_t;
  state_t state_q;
  logic [IdWidth-1:0] id_q;
  logic [AddrWidth-1:0] addr_q;
  logic [7:0] len_q;
  logic [7:0] beat_q;
  logic [2:0] prot_q;
  logic [2:0] size_q;

  function automatic logic supported(input logic [1:0] burst,
                                     input logic [2:0] size,
                                     input logic [AddrWidth-1:0] addr);
    supported = (burst == axi_pkg::BURST_INCR) && (size == 3'd2) &&
                (addr[1:0] == '0);
  endfunction

  function automatic logic upper_lane;
    logic [AddrWidth-1:0] beat_addr;
    begin
      beat_addr = addr_q + (AddrWidth'(beat_q) << size_q);
      upper_lane = beat_addr[2];
    end
  endfunction

  always_comb begin
    axi32.aw_ready = 1'b0;
    axi32.w_ready = 1'b0;
    axi32.b_id = id_q;
    axi32.b_resp = axi_pkg::RESP_SLVERR;
    axi32.b_user = '0;
    axi32.b_valid = 1'b0;
    axi32.ar_ready = 1'b0;
    axi32.r_id = id_q;
    axi32.r_data = '0;
    axi32.r_resp = axi_pkg::RESP_SLVERR;
    axi32.r_last = (beat_q == len_q);
    axi32.r_user = '0;
    axi32.r_valid = 1'b0;

    axi64.aw_id = id_q;
    axi64.aw_addr = addr_q;
    axi64.aw_len = len_q;
    axi64.aw_size = size_q;
    axi64.aw_burst = axi_pkg::BURST_INCR;
    axi64.aw_lock = 1'b0;
    axi64.aw_cache = '0;
    axi64.aw_prot = prot_q;
    axi64.aw_qos = '0;
    axi64.aw_region = '0;
    axi64.aw_atop = '0;
    axi64.aw_user = '0;
    axi64.aw_valid = 1'b0;
    axi64.w_data = upper_lane() ? {axi32.w_data, 32'b0} : {32'b0, axi32.w_data};
    axi64.w_strb = upper_lane() ? {axi32.w_strb, 4'b0} : {4'b0, axi32.w_strb};
    axi64.w_last = axi32.w_last;
    axi64.w_user = '0;
    axi64.w_valid = 1'b0;
    axi64.b_ready = 1'b0;
    axi64.ar_id = id_q;
    axi64.ar_addr = addr_q;
    axi64.ar_len = len_q;
    axi64.ar_size = size_q;
    axi64.ar_burst = axi_pkg::BURST_INCR;
    axi64.ar_lock = 1'b0;
    axi64.ar_cache = '0;
    axi64.ar_prot = prot_q;
    axi64.ar_qos = '0;
    axi64.ar_region = '0;
    axi64.ar_user = '0;
    axi64.ar_valid = 1'b0;
    axi64.r_ready = 1'b0;

    unique case (state_q)
      Idle: begin
        if (axi32.aw_valid) axi32.aw_ready = 1'b1;
        else if (axi32.ar_valid) axi32.ar_ready = 1'b1;
      end
      DownAw: axi64.aw_valid = 1'b1;
      DownW: begin
        axi64.w_valid = axi32.w_valid;
        axi32.w_ready = axi64.w_ready;
      end
      DownB: begin
        axi32.b_valid = axi64.b_valid;
        axi32.b_id = axi64.b_id;
        axi32.b_resp = axi64.b_resp;
        axi64.b_ready = axi32.b_ready;
      end
      DownAr: axi64.ar_valid = 1'b1;
      DownR: begin
        axi32.r_valid = axi64.r_valid;
        axi32.r_id = axi64.r_id;
        axi32.r_data = upper_lane() ? axi64.r_data[63:32] : axi64.r_data[31:0];
        axi32.r_resp = axi64.r_resp;
        axi32.r_last = axi64.r_last;
        axi64.r_ready = axi32.r_ready;
      end
      LocalWriteDrain: axi32.w_ready = 1'b1;
      LocalB: axi32.b_valid = 1'b1;
      LocalR: axi32.r_valid = 1'b1;
      default: ;
    endcase
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q <= Idle;
      id_q <= '0;
      addr_q <= '0;
      len_q <= '0;
      beat_q <= '0;
      prot_q <= '0;
      size_q <= 3'd2;
    end else begin
      unique case (state_q)
        Idle: begin
          if (axi32.aw_valid && axi32.aw_ready) begin
            id_q <= axi32.aw_id;
            addr_q <= axi32.aw_addr;
            len_q <= axi32.aw_len;
            beat_q <= '0;
            prot_q <= axi32.aw_prot;
            size_q <= axi32.aw_size;
            state_q <= supported(axi32.aw_burst, axi32.aw_size, axi32.aw_addr) ?
                       DownAw : LocalWriteDrain;
          end else if (axi32.ar_valid && axi32.ar_ready) begin
            id_q <= axi32.ar_id;
            addr_q <= axi32.ar_addr;
            len_q <= axi32.ar_len;
            beat_q <= '0;
            prot_q <= axi32.ar_prot;
            size_q <= axi32.ar_size;
            state_q <= supported(axi32.ar_burst, axi32.ar_size, axi32.ar_addr) ?
                       DownAr : LocalR;
          end
        end
        DownAw: if (axi64.aw_valid && axi64.aw_ready) state_q <= DownW;
        DownW: if (axi32.w_valid && axi32.w_ready) begin
          if (beat_q == len_q) state_q <= DownB;
          else beat_q <= beat_q + 1'b1;
        end
        DownB: if (axi64.b_valid && axi64.b_ready) state_q <= Idle;
        DownAr: if (axi64.ar_valid && axi64.ar_ready) state_q <= DownR;
        DownR: if (axi64.r_valid && axi64.r_ready) begin
          if (axi64.r_last || beat_q == len_q) state_q <= Idle;
          else beat_q <= beat_q + 1'b1;
        end
        LocalWriteDrain: if (axi32.w_valid && axi32.w_ready) begin
          if (beat_q == len_q || axi32.w_last) state_q <= LocalB;
          else beat_q <= beat_q + 1'b1;
        end
        LocalB: if (axi32.b_ready) state_q <= Idle;
        LocalR: if (axi32.r_ready) begin
          if (beat_q == len_q) state_q <= Idle;
          else beat_q <= beat_q + 1'b1;
        end
        default: state_q <= Idle;
      endcase
    end
  end
endmodule
