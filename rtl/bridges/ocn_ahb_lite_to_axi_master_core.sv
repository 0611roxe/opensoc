// AHB-Lite subordinate to AXI4 master ingress core.
//
// The core is intentionally source-clock-domain local.  It translates the
// AHB address/data pipeline into AXI and hands a conventional AXI master
// interface to ocn_axi_ingress_cdc.  Fixed AHB bursts are emitted as one AXI
// burst; undefined-length INCR bursts are conservatively emitted one beat at
// a time because AHB has no explicit end marker for that encoding.
module ocn_ahb_lite_to_axi_master_core #(
  parameter int unsigned AddrWidth = 32,
  parameter int unsigned DataWidth = 32,
  parameter int unsigned IdWidth = 4,
  parameter logic [IdWidth-1:0] SourceId = '0,
  parameter bit EnableBurstCoalesce = 1'b1,
  parameter bit DefaultNonSecure = 1'b1
) (
  input  logic clk_i,
  input  logic rst_ni,
  // Runtime controls are intentionally sampled at transaction boundaries.
  // An unconnected control retains the safe legacy behavior (enabled,
  // coalescing allowed, no counter clear) to keep the standalone wrapper
  // usable in simple integrations.
  input  logic enable_i,
  input  logic burst_coalesce_enable_i,
  input  logic counter_clear_i,

  input  logic [AddrWidth-1:0] haddr_i,
  input  logic [1:0] htrans_i,
  input  logic [2:0] hburst_i,
  input  logic hwrite_i,
  input  logic [2:0] hsize_i,
  input  logic [3:0] hprot_i,
  input  logic [DataWidth-1:0] hwdata_i,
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
  input  logic aw_ready_i,

  output logic [DataWidth-1:0] w_data_o,
  output logic [DataWidth/8-1:0] w_strb_o,
  output logic w_last_o,
  output logic w_valid_o,
  input  logic w_ready_i,

  input  logic [IdWidth-1:0] b_id_i,
  input  logic [1:0] b_resp_i,
  input  logic b_valid_i,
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
  input  logic ar_ready_i,

  input  logic [IdWidth-1:0] r_id_i,
  input  logic [DataWidth-1:0] r_data_i,
  input  logic [1:0] r_resp_i,
  input  logic r_last_i,
  input  logic r_valid_i,
  output logic r_ready_o,

  output logic idle_o,
  output logic [31:0] protocol_error_count_o,
  output logic [31:0] axi_error_count_o
);
  localparam logic [1:0] HTRANS_BUSY   = 2'b01;
  localparam logic [1:0] HTRANS_NONSEQ = 2'b10;
  localparam logic [1:0] HTRANS_SEQ    = 2'b11;
  localparam logic [1:0] AXI_RESP_OKAY = 2'b00;
  localparam logic [1:0] AXI_BURST_INCR  = 2'b01;
  localparam logic [1:0] AXI_BURST_WRAP  = 2'b10;
  localparam logic [2:0] MaxTransferSize = 3'($clog2(DataWidth / 8));

  typedef enum logic [3:0] {
    Idle,
    ReadCommand,
    ReadBeat,
    ReadAbortDrain,
    ReadErrorSecond,
    ReadWaitAddress,
    WriteCommand,
    WriteBeat,
    WriteAbortDrain,
    WriteAbortWaitB,
    WriteLastWaitB,
    WriteErrorSecond,
    WriteWaitAddress,
    LocalErrorFirst,
    LocalErrorSecond
  } state_t;

  state_t state_q;
  logic [AddrWidth-1:0] addr_q;
  logic [2:0] size_q;
  logic [2:0] burst_q;
  logic [3:0] prot_q;
  logic [4:0] total_beats_q;
  logic [4:0] accepted_beats_q;
  logic [4:0] completed_beats_q;
  logic coalesced_q;
  logic [DataWidth-1:0] read_data_q;
  // Only the data-bus lane is consumed below; retain the full calculated
  // address here so the wrap and increment rule has one implementation.
  /* verilator lint_off UNUSEDSIGNAL */
  logic [AddrWidth-1:0] write_beat_address;
  /* verilator lint_on UNUSEDSIGNAL */

  function automatic int unsigned fixed_burst_length(input logic [2:0] burst);
    case (burst)
      3'b000: fixed_burst_length = 1;
      3'b010, 3'b011: fixed_burst_length = 4;
      3'b100, 3'b101: fixed_burst_length = 8;
      3'b110, 3'b111: fixed_burst_length = 16;
      default: fixed_burst_length = 0;
    endcase
  endfunction

  function automatic logic is_wrap_burst(input logic [2:0] burst);
    begin
      is_wrap_burst = (burst == 3'b010) || (burst == 3'b100) || (burst == 3'b110);
    end
  endfunction

  function automatic logic [1:0] axi_burst_type(input logic [2:0] burst);
    begin
      if (is_wrap_burst(burst)) axi_burst_type = AXI_BURST_WRAP;
      else axi_burst_type = AXI_BURST_INCR;
    end
  endfunction

  function automatic logic [DataWidth/8-1:0] write_strobe(
    input logic [$clog2(DataWidth/8)-1:0] address_low,
    input logic [2:0] size
  );
    logic [DataWidth/8-1:0] strobe;
    int unsigned bytes;
    int unsigned lane;
    begin
      strobe = '0;
      bytes = 1 << size;
      lane = int'(address_low);
      for (int unsigned byte_index = 0; byte_index < DataWidth/8; byte_index++) begin
        if (byte_index >= lane && byte_index < lane + bytes)
          strobe[byte_index] = 1'b1;
      end
      write_strobe = strobe;
    end
  endfunction

  function automatic logic [AddrWidth-1:0] axi_beat_address(
    input logic [AddrWidth-1:0] base,
    input logic [4:0] beats,
    input logic [2:0] size,
    input logic [2:0] burst,
    input logic [4:0] beat_index
  );
    int unsigned bytes;
    int unsigned wrap_bytes;
    logic [AddrWidth-1:0] incremented;
    begin
      bytes = 1 << size;
      incremented = base + beat_index * bytes;
      if (is_wrap_burst(burst)) begin
        wrap_bytes = beats * bytes;
        axi_beat_address = (base & ~(wrap_bytes - 1)) | (incremented & (wrap_bytes - 1));
      end else begin
        axi_beat_address = incremented;
      end
    end
  endfunction

  function automatic logic command_is_legal(
    input logic [AddrWidth-1:0] address,
    input logic [2:0] size,
    input logic [2:0] burst
  );
    int unsigned beats;
    int unsigned bytes;
    int unsigned low_offset;
    begin
      bytes = 1 << size;
      beats = fixed_burst_length(burst);
      command_is_legal = 1'b1;
      if (size > MaxTransferSize || (address & (bytes - 1)) != 0) begin
        command_is_legal = 1'b0;
      end
      // AHB fixed bursts may not cross a 1 KiB boundary.  An undefined INCR
      // is checked one beat at a time because it is not coalesced.
      if (command_is_legal && beats != 0) begin
        if (is_wrap_burst(burst))
          low_offset = int'(address[9:0]);
        else
          low_offset = int'(address[9:0]) + (beats - 1) * bytes;
        if (low_offset >= 1024)
          command_is_legal = 1'b0;
      end
    end
  endfunction

  function automatic logic [2:0] map_prot(input logic [1:0] hprot);
    // AHB HPROT[0] is data(1)/opcode(0); HPROT[1] is privileged(1).
    // AXI AxPROT[2] is instruction(1), AxPROT[0] is unprivileged(1).
    map_prot = {~hprot[0], DefaultNonSecure, ~hprot[1]};
  endfunction

  function automatic logic [3:0] map_cache(input logic [1:0] hprot);
    // Preserve the architecturally meaningful cacheable/bufferable intent
    // without fabricating allocate attributes not present on AHB-Lite.
    map_cache = {hprot[1], 1'b0, hprot[0], hprot[0]};
  endfunction

  function automatic logic is_final_beat;
    is_final_beat = (completed_beats_q + 1'b1) >= total_beats_q;
  endfunction

  task automatic launch_address(input logic allow_seq);
    int unsigned fixed_beats;
    logic use_coalesce;
    begin
      if (htrans_i == HTRANS_NONSEQ || (allow_seq && htrans_i == HTRANS_SEQ)) begin
        fixed_beats = fixed_burst_length(hburst_i);
        use_coalesce = EnableBurstCoalesce && (burst_coalesce_enable_i !== 1'b0) &&
                       (fixed_beats != 0);
        addr_q <= haddr_i;
        size_q <= hsize_i;
        burst_q <= hburst_i;
        prot_q <= hprot_i;
        coalesced_q <= use_coalesce;
        total_beats_q <= use_coalesce ? fixed_beats[4:0] : 5'd1;
        accepted_beats_q <= 5'd1;
        completed_beats_q <= '0;
        if (enable_i === 1'b0) begin
          // Do not launch an AXI request while software has disabled this
          // ingress.  AHB receives the normal two-cycle ERROR response.
          protocol_error_count_o <= protocol_error_count_o + 1'b1;
          state_q <= LocalErrorFirst;
        end else if (!command_is_legal(haddr_i, hsize_i, hburst_i)) begin
          protocol_error_count_o <= protocol_error_count_o + 1'b1;
          state_q <= LocalErrorFirst;
        end else if (hwrite_i) begin
          state_q <= WriteCommand;
        end else begin
          state_q <= ReadCommand;
        end
      end else if (htrans_i == HTRANS_SEQ && !allow_seq) begin
        protocol_error_count_o <= protocol_error_count_o + 1'b1;
        state_q <= LocalErrorFirst;
      end else begin
        state_q <= Idle;
      end
    end
  endtask

  task automatic continue_or_wait(input logic is_read);
    begin
      if (coalesced_q && !is_final_beat()) begin
        if (htrans_i == HTRANS_SEQ) begin
          accepted_beats_q <= accepted_beats_q + 1'b1;
          completed_beats_q <= completed_beats_q + 1'b1;
          state_q <= is_read ? ReadBeat : WriteBeat;
        end else if (htrans_i == HTRANS_BUSY) begin
          completed_beats_q <= completed_beats_q + 1'b1;
          state_q <= is_read ? ReadWaitAddress : WriteWaitAddress;
        end else begin
          protocol_error_count_o <= protocol_error_count_o + 1'b1;
          completed_beats_q <= completed_beats_q + 1'b1;
          // AXI has already accepted a fixed-length AW/AR.  A malformed
          // AHB continuation must therefore never start a new request while
          // the original AXI burst is incomplete.  Drain the remaining AXI
          // beats first, then return the deterministic AHB ERROR response.
          state_q <= is_read ? ReadAbortDrain : WriteAbortDrain;
        end
      end else begin
        // A non-coalesced burst is deliberately represented by one AXI
        // transaction per AHB beat.  Its successor therefore arrives as
        // SEQ even though this AXI transaction has completed.
        launch_address(!coalesced_q);
      end
    end
  endtask

  always_comb begin
    hready_o = 1'b0;
    hresp_o = 1'b0;
    hrdata_o = read_data_q;

    aw_id_o = SourceId;
    aw_addr_o = addr_q;
    aw_len_o = {3'b0, total_beats_q} - 8'd1;
    aw_size_o = size_q;
    aw_burst_o = axi_burst_type(burst_q);
    aw_lock_o = 1'b0;
    aw_cache_o = map_cache(prot_q[3:2]);
    aw_prot_o = map_prot(prot_q[1:0]);
    aw_valid_o = 1'b0;

    w_data_o = hwdata_i;
    write_beat_address = axi_beat_address(addr_q, total_beats_q, size_q,
                                          burst_q, completed_beats_q);
    w_strb_o = write_strobe(write_beat_address[$clog2(DataWidth/8)-1:0], size_q);
    w_last_o = is_final_beat();
    w_valid_o = 1'b0;
    b_ready_o = 1'b0;

    ar_id_o = SourceId;
    ar_addr_o = addr_q;
    ar_len_o = {3'b0, total_beats_q} - 8'd1;
    ar_size_o = size_q;
    ar_burst_o = axi_burst_type(burst_q);
    ar_lock_o = 1'b0;
    ar_cache_o = map_cache(prot_q[3:2]);
    ar_prot_o = map_prot(prot_q[1:0]);
    ar_valid_o = 1'b0;
    r_ready_o = 1'b0;

    unique case (state_q)
      Idle: begin
        hready_o = 1'b1;
      end
      ReadWaitAddress, WriteWaitAddress: begin
        // SEQ resumes a fixed burst and BUSY is a legal bubble.  Any other
        // address phase is held off so it cannot be accepted while the
        // previous AXI fixed burst is being drained as a protocol error.
        hready_o = (htrans_i == HTRANS_SEQ) || (htrans_i == HTRANS_BUSY);
      end
      ReadCommand: ar_valid_o = 1'b1;
      ReadBeat: begin
        r_ready_o = 1'b1;
        if (r_valid_i) begin
          // AHB samples read data in the same data phase in which HREADY
          // completes.  Do not wait for the sequential capture below.
          hrdata_o = r_data_i;
          if (r_resp_i == AXI_RESP_OKAY) begin
            if (!coalesced_q || is_final_beat() ||
                htrans_i == HTRANS_SEQ || htrans_i == HTRANS_BUSY)
              hready_o = 1'b1;
            // An invalid continuation is a local AHB protocol fault, not an
            // AXI RRESP fault.  Hold HREADY low while the already-issued AR
            // is drained; the standard two-cycle ERROR starts only once the
            // drain is complete.
          end else begin
            hready_o = 1'b0;
            hresp_o = 1'b1;
          end
        end
      end
      ReadAbortDrain: begin
        // The AHB side remains stalled until every R beat promised by the
        // already-issued AR has been consumed.  No read data is exposed for
        // the aborted transaction.
        r_ready_o = 1'b1;
      end
      ReadErrorSecond, WriteErrorSecond, LocalErrorSecond: begin
        hready_o = 1'b1;
        hresp_o = 1'b1;
      end
      WriteCommand: aw_valid_o = 1'b1;
      WriteBeat: begin
        w_valid_o = 1'b1;
        if (!is_final_beat())
          hready_o = w_ready_i &&
                     (htrans_i == HTRANS_SEQ || htrans_i == HTRANS_BUSY);
      end
      WriteAbortDrain: begin
        // An AXI fixed write cannot end early.  Supply inert remaining beats
        // (zero strobes) until WLAST, then consume B before reporting the
        // AHB protocol error.  This preserves AXI channel integrity without
        // committing any fabricated byte lanes at the target.
        w_data_o = '0;
        w_strb_o = '0;
        w_valid_o = 1'b1;
      end
      WriteAbortWaitB: begin
        b_ready_o = 1'b1;
      end
      WriteLastWaitB: begin
        b_ready_o = 1'b1;
        if (b_valid_i) begin
          if (b_resp_i == AXI_RESP_OKAY) hready_o = 1'b1;
          else begin
            hready_o = 1'b0;
            hresp_o = 1'b1;
          end
        end
      end
      LocalErrorFirst: begin
        hready_o = 1'b0;
        hresp_o = 1'b1;
      end
      default: ;
    endcase
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q <= Idle;
      addr_q <= '0;
      size_q <= '0;
      burst_q <= 3'b000;
      prot_q <= '0;
      total_beats_q <= '0;
      accepted_beats_q <= '0;
      completed_beats_q <= '0;
      coalesced_q <= 1'b0;
      read_data_q <= '0;
      protocol_error_count_o <= '0;
      axi_error_count_o <= '0;
    end else if (counter_clear_i === 1'b1) begin
      protocol_error_count_o <= '0;
      axi_error_count_o <= '0;
    end else begin
      unique case (state_q)
        Idle: begin
          // hready_o is unconditionally high in Idle (see always_comb).
          launch_address(1'b0);
        end
        ReadCommand: begin
          if (ar_valid_o && ar_ready_i) state_q <= ReadBeat;
        end
        ReadBeat: begin
          if (r_valid_i && r_ready_o) begin
            read_data_q <= r_data_i;
            if (r_id_i != SourceId || r_last_i != is_final_beat())
              protocol_error_count_o <= protocol_error_count_o + 1'b1;
            if (r_resp_i != AXI_RESP_OKAY) begin
              axi_error_count_o <= axi_error_count_o + 1'b1;
              state_q <= ReadErrorSecond;
            end else begin
              continue_or_wait(1'b1);
            end
          end
        end
        ReadAbortDrain: begin
          if (r_valid_i && r_ready_o) begin
            if (r_id_i != SourceId || r_last_i != is_final_beat())
              protocol_error_count_o <= protocol_error_count_o + 1'b1;
            if (r_resp_i != AXI_RESP_OKAY)
              axi_error_count_o <= axi_error_count_o + 1'b1;
            if (is_final_beat()) begin
              state_q <= LocalErrorFirst;
            end else begin
              completed_beats_q <= completed_beats_q + 1'b1;
            end
          end
        end
        ReadErrorSecond: begin
          continue_or_wait(1'b1);
        end
        ReadWaitAddress: begin
          if (htrans_i == HTRANS_SEQ) begin
            accepted_beats_q <= accepted_beats_q + 1'b1;
            state_q <= ReadBeat;
          end else if (htrans_i != HTRANS_BUSY) begin
            protocol_error_count_o <= protocol_error_count_o + 1'b1;
            state_q <= ReadAbortDrain;
          end
        end
        WriteCommand: begin
          if (aw_valid_o && aw_ready_i) state_q <= WriteBeat;
        end
        WriteBeat: begin
          if (w_valid_o && w_ready_i) begin
            if (is_final_beat()) begin
              state_q <= WriteLastWaitB;
            end else begin
              continue_or_wait(1'b0);
            end
          end
        end
        WriteAbortDrain: begin
          if (w_valid_o && w_ready_i) begin
            if (is_final_beat()) begin
              state_q <= WriteAbortWaitB;
            end else begin
              completed_beats_q <= completed_beats_q + 1'b1;
            end
          end
        end
        WriteAbortWaitB: begin
          if (b_valid_i && b_ready_o) begin
            if (b_id_i != SourceId)
              protocol_error_count_o <= protocol_error_count_o + 1'b1;
            if (b_resp_i != AXI_RESP_OKAY)
              axi_error_count_o <= axi_error_count_o + 1'b1;
            state_q <= LocalErrorFirst;
          end
        end
        WriteLastWaitB: begin
          if (b_valid_i && b_ready_o) begin
            if (b_id_i != SourceId)
              protocol_error_count_o <= protocol_error_count_o + 1'b1;
            if (b_resp_i != AXI_RESP_OKAY) begin
              axi_error_count_o <= axi_error_count_o + 1'b1;
              state_q <= WriteErrorSecond;
            end else begin
              launch_address(!coalesced_q);
            end
          end
        end
        WriteErrorSecond: begin
          launch_address(!coalesced_q);
        end
        WriteWaitAddress: begin
          if (htrans_i == HTRANS_SEQ) begin
            accepted_beats_q <= accepted_beats_q + 1'b1;
            state_q <= WriteBeat;
          end else if (htrans_i != HTRANS_BUSY) begin
            protocol_error_count_o <= protocol_error_count_o + 1'b1;
            state_q <= WriteAbortDrain;
          end
        end
        LocalErrorFirst: state_q <= LocalErrorSecond;
        LocalErrorSecond: launch_address(1'b0);
        default: state_q <= Idle;
      endcase
    end
  end

  assign idle_o = state_q == Idle;
endmodule
