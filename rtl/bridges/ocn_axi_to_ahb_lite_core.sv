// Scalar implementation shared by the AXI/AHB interface wrapper and bounded
// formal checks. Unsupported attributes and malformed WLAST/WSTRB complete
// locally with SLVERR and never issue an active AHB transfer.
module ocn_axi_to_ahb_lite_core #(
  parameter int unsigned AddrWidth = 32,
  parameter int unsigned DataWidth = 32,
  parameter int unsigned IdWidth = 4
) (
  input logic clk_i,
  input logic rst_ni,
  input logic [IdWidth-1:0] aw_id_i,
  input logic [AddrWidth-1:0] aw_addr_i,
  input logic [7:0] aw_len_i,
  input logic [2:0] aw_size_i,
  input logic [1:0] aw_burst_i,
  input logic [5:0] aw_atop_i,
  input logic aw_valid_i,
  output logic aw_ready_o,
  input logic [DataWidth-1:0] w_data_i,
  input logic [DataWidth/8-1:0] w_strb_i,
  input logic w_last_i,
  input logic w_valid_i,
  output logic w_ready_o,
  output logic [IdWidth-1:0] b_id_o,
  output logic [1:0] b_resp_o,
  output logic b_valid_o,
  input logic b_ready_i,
  input logic [IdWidth-1:0] ar_id_i,
  input logic [AddrWidth-1:0] ar_addr_i,
  input logic [7:0] ar_len_i,
  input logic [2:0] ar_size_i,
  input logic [1:0] ar_burst_i,
  input logic ar_valid_i,
  output logic ar_ready_o,
  output logic [IdWidth-1:0] r_id_o,
  output logic [DataWidth-1:0] r_data_o,
  output logic [1:0] r_resp_o,
  output logic r_last_o,
  output logic r_valid_o,
  input logic r_ready_i,
  output logic [AddrWidth-1:0] haddr_o,
  output logic [1:0] htrans_o,
  output logic [2:0] hburst_o,
  output logic hwrite_o,
  output logic [2:0] hsize_o,
  output logic [DataWidth-1:0] hwdata_o,
  input logic hready_i,
  input logic [DataWidth-1:0] hrdata_i,
  input logic hresp_i
);
  typedef enum logic [2:0] {Idle, WriteData, WriteResponse, ReadTransfer,
                            ReadResponse, ReadLastResponse} state_t;
  state_t state_q;
  logic [AddrWidth-1:0] addr_q;
  logic [7:0] beats_q;
  logic [2:0] size_q;
  logic [IdWidth-1:0] id_q;
  logic write_error_q;
  logic read_error_q;
  // An AHB-Lite transfer has a distinct address phase followed by its data
  // phase.  The former scalar implementation sampled HREADY/HRESP in the
  // same edge that it first asserted NONSEQ, which made a combinational
  // subordinate appear to complete immediately.  Track the issued address
  // phase so the response is sampled only on a later HREADY-high data phase.
  logic ahb_phase_issued_q;
  logic [DataWidth-1:0] rdata_q;
  logic [DataWidth-1:0] hwdata_q;
  logic wlast_q;
  logic [1:0] rresp_q;
  localparam int unsigned ByteLanes = DataWidth / 8;
  // Keep this at one for an 8-bit data path so declarations and call sites
  // remain legal; the function below forces its only valid lane to zero.
  localparam int unsigned ByteLaneBits = (ByteLanes > 1) ? $clog2(ByteLanes) : 1;
  localparam logic [2:0] MaxTransferSize = 3'($clog2(DataWidth/8));
  localparam logic [1:0] BurstIncr = 2'b01;
  localparam logic [1:0] RespOkay = 2'b00;
  localparam logic [1:0] RespSlvErr = 2'b10;

  function automatic logic supported_burst(
    input logic [1:0] burst, input logic [2:0] size, input logic [AddrWidth-1:0] addr
  );
    supported_burst = (burst == BurstIncr) && (size <= MaxTransferSize) &&
                      ((addr & ((1 << size) - 1)) == '0);
  endfunction

  function automatic logic supported_write(
    input logic [1:0] burst, input logic [2:0] size,
    input logic [AddrWidth-1:0] addr, input logic [5:0] atop
  );
    // AHB-Lite has no atomic-operation encoding.  Do not silently degrade an
    // AXI atomic request into a normal write.
    supported_write = supported_burst(burst, size, addr) && (atop == '0);
  endfunction

  function automatic logic write_strobe_legal(
    input logic [DataWidth/8-1:0] strobe,
    input logic [ByteLaneBits-1:0] lane_address,
    input logic [2:0] size
  );
    logic [DataWidth/8-1:0] expected;
    int unsigned byte_count;
    int unsigned first_lane;
    begin
      expected = '0;
      byte_count = 1 << size;
      first_lane = (ByteLanes > 1) ? int'(lane_address) : 0;
      if (size <= MaxTransferSize && (first_lane + byte_count) <= ByteLanes)
        expected = ({ByteLanes{1'b1}} >> (ByteLanes - byte_count)) << first_lane;
      write_strobe_legal = (strobe == expected);
    end
  endfunction

  always_comb begin
    aw_ready_o = 1'b0;
    w_ready_o = 1'b0;
    b_valid_o = 1'b0;
    b_id_o = id_q;
    b_resp_o = write_error_q ? RespSlvErr : RespOkay;
    ar_ready_o = 1'b0;
    r_valid_o = 1'b0;
    r_id_o = id_q;
    r_data_o = rdata_q;
    r_resp_o = rresp_q;
    r_last_o = (state_q == ReadLastResponse);
    haddr_o = addr_q;
    htrans_o = 2'b00;
    hburst_o = 3'b000;
    hwrite_o = (state_q == WriteData);
    hsize_o = size_q;
    // AXI WDATA is only guaranteed until its handshake.  AHB writes carry
    // that value in the subsequent data phase (and throughout any wait), so
    // retain it independently of the AXI channel.
    hwdata_o = hwdata_q;
    case (state_q)
      Idle: begin
        if (aw_valid_i) aw_ready_o = 1'b1;
        else if (ar_valid_i) ar_ready_o = 1'b1;
      end
      WriteData: begin
        // Do not advertise a second W handshake while the prior W beat is in
        // its AHB data phase.  AXI may present that next beat immediately;
        // accepting it here would drop it because only one beat is buffered.
        w_ready_o = !ahb_phase_issued_q &&
                    (write_error_q ||
                     (w_valid_i && (!write_strobe_legal(w_strb_i, addr_q[ByteLaneBits-1:0], size_q) ||
                                    (w_last_i != (beats_q == 0)))) ||
                     hready_i);
        // Keep the accepted address/control stable while the subordinate
        // extends its data phase.  Once HREADY returns high, drive IDLE for
        // the following address phase so the subordinate cannot accept the
        // same transfer twice.
        if (!write_error_q &&
            (ahb_phase_issued_q ||
             (w_valid_i && write_strobe_legal(w_strb_i, addr_q[ByteLaneBits-1:0], size_q) &&
              (w_last_i == (beats_q == 0))))) begin
          if (!ahb_phase_issued_q || !hready_i)
            htrans_o = 2'b10;
        end
      end
      WriteResponse: b_valid_o = 1'b1;
      ReadTransfer: if (!read_error_q &&
                         (!ahb_phase_issued_q || !hready_i)) htrans_o = 2'b10;
      ReadResponse, ReadLastResponse: r_valid_o = 1'b1;
      default: ;
    endcase
  end

`ifdef OCN_FORMAL_PROGRESS_256
  // For every representable 8-bit remaining-beat value, check the local AHB
  // command and the successor state.  This proves the counter recurrence,
  // including the 255-to-0 terminal edge, without unrolling 1285 cycles.
  logic formal_history_valid_q = 1'b0;
  always_ff @(posedge clk_i) formal_history_valid_q <= 1'b1;

  always @* begin : p_progress_256_outputs
    if ((state_q == WriteData) && !write_error_q && !ahb_phase_issued_q && hready_i &&
        w_valid_i && write_strobe_legal(w_strb_i, addr_q[ByteLaneBits-1:0], size_q) &&
        (w_last_i == (beats_q == 0))) begin
      assert (w_ready_o);
      assert (htrans_o == 2'b10);
      assert (hwrite_o);
      assert (haddr_o == addr_q);
      assert (hsize_o == size_q);
    end
    if ((state_q == WriteData) && ahb_phase_issued_q && hready_i)
      assert (htrans_o == 2'b00);
    if ((state_q == ReadTransfer) && !read_error_q && !ahb_phase_issued_q) begin
      assert (htrans_o == 2'b10);
      assert (!hwrite_o);
      assert (haddr_o == addr_q);
      assert (hsize_o == size_q);
    end
    if ((state_q == ReadTransfer) && ahb_phase_issued_q && hready_i)
      assert (htrans_o == 2'b00);
    if (state_q == WriteResponse) begin
      assert (b_valid_o);
      assert (b_id_o == id_q);
    end
    if ((state_q == ReadResponse) || (state_q == ReadLastResponse)) begin
      assert (r_valid_o);
      assert (r_id_o == id_q);
      assert (r_last_o == (state_q == ReadLastResponse));
    end
  end

  always_ff @(posedge clk_i) begin : p_progress_256_successors
    if (formal_history_valid_q && rst_ni && $past(rst_ni)) begin
      if ($past(state_q == WriteData && !write_error_q && !ahb_phase_issued_q && hready_i &&
                w_valid_i && write_strobe_legal(w_strb_i, addr_q[ByteLaneBits-1:0], size_q) &&
                (w_last_i == (beats_q == 0)))) begin
        assert (state_q == WriteData);
        assert (ahb_phase_issued_q);
        assert (beats_q == $past(beats_q));
        assert (addr_q == $past(addr_q));
      end
      if ($past(state_q == WriteData && ahb_phase_issued_q && hready_i)) begin
        assert (!ahb_phase_issued_q);
        if ($past(beats_q) == 0) begin
          assert (state_q == WriteResponse);
        end else begin
          assert (state_q == WriteData);
          assert (beats_q == ($past(beats_q) - 1'b1));
          assert (addr_q == ($past(addr_q) + (1 << $past(size_q))));
        end
      end
      if ($past(state_q == ReadTransfer && !read_error_q && !ahb_phase_issued_q)) begin
        assert (state_q == ReadTransfer);
        assert (ahb_phase_issued_q);
        assert (beats_q == $past(beats_q));
        assert (addr_q == $past(addr_q));
      end
      if ($past(state_q == ReadTransfer && !read_error_q && ahb_phase_issued_q && hready_i)) begin
        assert (!ahb_phase_issued_q);
        assert (state_q == (($past(beats_q) == 0) ? ReadLastResponse : ReadResponse));
        assert (rdata_q == $past(hrdata_i));
      end
      if ($past(state_q == ReadResponse && r_ready_i)) begin
        assert (state_q == ReadTransfer);
        assert (!ahb_phase_issued_q);
        assert (beats_q == ($past(beats_q) - 1'b1));
        assert (addr_q == ($past(addr_q) + (1 << $past(size_q))));
      end
      if ($past(state_q == ReadLastResponse && r_ready_i))
        assert (state_q == Idle);
    end
  end
`endif

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q <= Idle;
      addr_q <= '0;
      beats_q <= '0;
      size_q <= '0;
      id_q <= '0;
      write_error_q <= 1'b0;
      read_error_q <= 1'b0;
      ahb_phase_issued_q <= 1'b0;
      rdata_q <= '0;
      hwdata_q <= '0;
      wlast_q <= 1'b0;
      rresp_q <= RespOkay;
    end else begin
      case (state_q)
        Idle: begin
          if (aw_valid_i) begin
            addr_q <= aw_addr_i;
            beats_q <= aw_len_i;
            size_q <= aw_size_i;
            id_q <= aw_id_i;
            write_error_q <= !supported_write(aw_burst_i, aw_size_i, aw_addr_i, aw_atop_i);
            ahb_phase_issued_q <= 1'b0;
            state_q <= WriteData;
          end else if (ar_valid_i) begin
            addr_q <= ar_addr_i;
            beats_q <= ar_len_i;
            size_q <= ar_size_i;
            id_q <= ar_id_i;
            read_error_q <= !supported_burst(ar_burst_i, ar_size_i, ar_addr_i);
            rresp_q <= supported_burst(ar_burst_i, ar_size_i, ar_addr_i) ?
                       RespOkay : RespSlvErr;
            rdata_q <= '0;
            ahb_phase_issued_q <= 1'b0;
            state_q <= ReadTransfer;
          end
        end
        WriteData: begin
          if (!ahb_phase_issued_q) begin
            if (w_valid_i && w_ready_o) begin
              if (write_error_q || !write_strobe_legal(w_strb_i, addr_q[ByteLaneBits-1:0], size_q) ||
                  (w_last_i != (beats_q == 0))) begin
                write_error_q <= 1'b1;
                if (w_last_i || (beats_q == 0)) state_q <= WriteResponse;
              end else begin
                // The active address phase is accepted on this edge.  Do not
                // consume its response until a subsequent data phase.
                hwdata_q <= w_data_i;
                wlast_q <= w_last_i;
                ahb_phase_issued_q <= 1'b1;
              end
            end
          end else if (hready_i) begin
            ahb_phase_issued_q <= 1'b0;
            if (beats_q == 0 || wlast_q) begin
              write_error_q <= hresp_i;
              state_q <= WriteResponse;
            end else begin
              addr_q <= addr_q + (1 << size_q);
              beats_q <= beats_q - 1'b1;
            end
          end
        end
        WriteResponse: if (b_ready_i) state_q <= Idle;
        ReadTransfer: if (read_error_q) begin
          ahb_phase_issued_q <= 1'b0;
          state_q <= (beats_q == 0) ? ReadLastResponse : ReadResponse;
        end else if (!ahb_phase_issued_q) begin
          ahb_phase_issued_q <= 1'b1;
        end else if (hready_i) begin
          ahb_phase_issued_q <= 1'b0;
          rdata_q <= hrdata_i;
          if (hresp_i) rresp_q <= RespSlvErr;
          state_q <= (beats_q == 0) ? ReadLastResponse : ReadResponse;
        end
        ReadResponse: if (r_ready_i) begin
          addr_q <= addr_q + (1 << size_q);
          beats_q <= beats_q - 1'b1;
          ahb_phase_issued_q <= 1'b0;
          state_q <= ReadTransfer;
        end
        ReadLastResponse: if (r_ready_i) state_q <= Idle;
        default: state_q <= Idle;
      endcase
    end
  end
endmodule
