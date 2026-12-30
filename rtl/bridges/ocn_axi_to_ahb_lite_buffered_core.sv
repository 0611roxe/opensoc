// One AHB-Lite initiator with decoupled AXI responses.  A slow AXI B/R
// consumer must not prevent another source from using the shared AHB target.
module ocn_axi_to_ahb_lite_buffered_core #(
  parameter int unsigned AddrWidth = 32,
  parameter int unsigned DataWidth = 32,
  parameter int unsigned IdWidth = 4,
  parameter int unsigned ReadResponseDepth = 256,
  parameter int unsigned WriteResponseDepth = 16
) (
  input logic clk_i, input logic rst_ni,
  input logic [IdWidth-1:0] aw_id_i, input logic [AddrWidth-1:0] aw_addr_i,
  input logic [7:0] aw_len_i, input logic [2:0] aw_size_i,
  input logic [1:0] aw_burst_i, input logic [5:0] aw_atop_i,
  input logic aw_valid_i, output logic aw_ready_o,
  input logic [DataWidth-1:0] w_data_i, input logic [DataWidth/8-1:0] w_strb_i,
  input logic w_last_i, input logic w_valid_i, output logic w_ready_o,
  output logic [IdWidth-1:0] b_id_o, output logic [1:0] b_resp_o,
  output logic b_valid_o, input logic b_ready_i,
  input logic [IdWidth-1:0] ar_id_i, input logic [AddrWidth-1:0] ar_addr_i,
  input logic [7:0] ar_len_i, input logic [2:0] ar_size_i,
  input logic [1:0] ar_burst_i, input logic ar_valid_i, output logic ar_ready_o,
  output logic [IdWidth-1:0] r_id_o, output logic [DataWidth-1:0] r_data_o,
  output logic [1:0] r_resp_o, output logic r_last_o, output logic r_valid_o,
  input logic r_ready_i,
  output logic [AddrWidth-1:0] haddr_o, output logic [1:0] htrans_o,
  output logic [2:0] hburst_o, output logic hwrite_o, output logic [2:0] hsize_o,
  output logic [DataWidth-1:0] hwdata_o, input logic hready_i,
  input logic [DataWidth-1:0] hrdata_i, input logic hresp_i
);
  localparam int unsigned RPtrWidth = $clog2(ReadResponseDepth);
  localparam int unsigned BPtrWidth = $clog2(WriteResponseDepth);
  localparam int unsigned RCountWidth = $clog2(ReadResponseDepth + 1);
  localparam int unsigned BCountWidth = $clog2(WriteResponseDepth + 1);
  localparam logic [2:0] MaxTransferSize = 3'($clog2(DataWidth/8));
  localparam logic [1:0] BurstIncr = 2'b01;
  localparam logic [1:0] RespOkay = 2'b00;
  localparam logic [1:0] RespSlvErr = 2'b10;
  typedef enum logic [1:0] {Idle, WriteData, ReadTransfer} state_t;
  state_t state_q;

  logic [AddrWidth-1:0] addr_q;
  logic [7:0] beats_q;
  logic [2:0] size_q;
  logic [IdWidth-1:0] id_q;
  logic write_error_q, read_error_q, ahb_phase_issued_q, wlast_q;
  logic [DataWidth-1:0] hwdata_q;
  logic [AddrWidth-1:0] write_addr_q;
  logic [2:0] write_size_q;

  logic [IdWidth-1:0] b_id_mem [0:WriteResponseDepth-1];
  logic [1:0] b_resp_mem [0:WriteResponseDepth-1];
  logic [BPtrWidth-1:0] b_wr_ptr_q, b_rd_ptr_q;
  logic [BCountWidth-1:0] b_count_q;
  logic [IdWidth-1:0] r_id_mem [0:ReadResponseDepth-1];
  logic [DataWidth-1:0] r_data_mem [0:ReadResponseDepth-1];
  logic [1:0] r_resp_mem [0:ReadResponseDepth-1];
  logic r_last_mem [0:ReadResponseDepth-1];
  logic [RPtrWidth-1:0] r_wr_ptr_q, r_rd_ptr_q;
  logic [RCountWidth-1:0] r_count_q;
  logic r_present_bubble_q;
  logic b_push_c, b_pop_c, r_push_c, r_pop_c;
  logic [IdWidth-1:0] b_push_id_c, r_push_id_c;
  logic [1:0] b_push_resp_c, r_push_resp_c;
  logic [DataWidth-1:0] r_push_data_c;
  logic r_push_last_c;

  function automatic logic supported_burst(input logic [1:0] burst,
                                            input logic [2:0] size,
                                            input logic [AddrWidth-1:0] addr);
    supported_burst = (burst == BurstIncr) && (size <= MaxTransferSize) &&
                      ((addr & ((1 << size) - 1)) == '0);
  endfunction
  function automatic logic supported_write(input logic [1:0] burst,
                                            input logic [2:0] size,
                                            input logic [AddrWidth-1:0] addr,
                                            input logic [5:0] atop);
    supported_write = supported_burst(burst, size, addr) && (atop == '0);
  endfunction

  function automatic logic [2:0] strobe_size(input logic [DataWidth/8-1:0] strobe);
    logic seen_one;
    logic contiguous;
    int unsigned first_lane;
    int unsigned last_lane;
    int unsigned byte_count;
    begin
      // Keep this width-independent.  The previous 4-bit case statement
      // rejected a legal 64-bit full-word strobe (8'hff) as size 7.
      seen_one = 1'b0;
      contiguous = 1'b1;
      first_lane = 0;
      last_lane = 0;
      byte_count = 0;
      for (int unsigned lane = 0; lane < DataWidth/8; lane++) begin
        if (strobe[lane]) begin
          if (!seen_one) first_lane = lane;
          last_lane = lane;
          seen_one = 1'b1;
          byte_count++;
        end
      end
      if (!seen_one) begin
        strobe_size = 3'd7;
      end else begin
        for (int unsigned lane = 0; lane < DataWidth/8; lane++) begin
          if ((lane >= first_lane) && (lane <= last_lane) && !strobe[lane])
            contiguous = 1'b0;
        end
        if (!contiguous) strobe_size = 3'd7;
        else begin
          case (byte_count)
            1: strobe_size = 3'd0;
            2: strobe_size = 3'd1;
            4: strobe_size = 3'd2;
            8: strobe_size = 3'd3;
            default: strobe_size = 3'd7;
          endcase
        end
      end
    end
  endfunction

  function automatic logic [AddrWidth-1:0] write_ahb_addr(
    input logic [AddrWidth-1:0] address,
    input logic [DataWidth/8-1:0] strobe,
    input logic [2:0] size
  );
    logic [AddrWidth-1:0] lane;
    begin
      lane = '0;
      for (int unsigned index = 0; index < DataWidth/8; index++)
        if (strobe[index]) lane = index;
      // Support legacy AXI32 producers that encode a subword store as a
      // word-sized command with a partial strobe. Native narrow AXI retains
      // its byte address and therefore needs no extra lane offset.
      write_ahb_addr = (size == MaxTransferSize && strobe_size(strobe) < MaxTransferSize) ?
                       address + lane : address;
    end
  endfunction

  function automatic logic write_strobe_legal(
    input logic [DataWidth/8-1:0] strobe,
    input logic [AddrWidth-1:0] address,
    input logic [2:0] size
  );
    logic [DataWidth/8-1:0] expected;
    logic [2:0] access_size;
    int unsigned byte_count;
    int unsigned first_lane;
    begin
      access_size = strobe_size(strobe);
      expected = '0;
      if (size == MaxTransferSize) begin
        write_strobe_legal = (address[$clog2(DataWidth/8)-1:0] == '0) &&
                             (access_size <= MaxTransferSize);
      end else begin
        byte_count = 1 << size;
        first_lane = int'(address % (DataWidth/8));
        if (size <= MaxTransferSize && (first_lane + byte_count) <= (DataWidth/8)) begin
          // Keep the loop bound constant for FPGA synthesis.  A dynamic
          // byte_count bound is simulation-equivalent but can make Vivado's
          // elaborator fail to prove convergence for parameterized widths.
          for (int unsigned lane = 0; lane < DataWidth/8; lane++)
            if (lane < byte_count) expected[first_lane + lane] = 1'b1;
        end
        write_strobe_legal = (strobe == expected);
      end
    end
  endfunction

  always_comb begin
    aw_ready_o = 1'b0; w_ready_o = 1'b0; ar_ready_o = 1'b0;
    b_valid_o = (b_count_q != 0); b_id_o = b_id_mem[b_rd_ptr_q];
    b_resp_o = b_resp_mem[b_rd_ptr_q];
    r_valid_o = (r_count_q != 0) && !r_present_bubble_q; r_id_o = r_id_mem[r_rd_ptr_q];
    r_data_o = r_data_mem[r_rd_ptr_q]; r_resp_o = r_resp_mem[r_rd_ptr_q];
    r_last_o = r_last_mem[r_rd_ptr_q];
    haddr_o = addr_q; htrans_o = 2'b00; hburst_o = 3'b000;
    hwrite_o = (state_q == WriteData); hsize_o = size_q; hwdata_o = hwdata_q;
    if (state_q == WriteData) begin
      if (!ahb_phase_issued_q && w_valid_i && write_strobe_legal(w_strb_i, addr_q, size_q)) begin
        haddr_o = write_ahb_addr(addr_q, w_strb_i, size_q);
        hsize_o = strobe_size(w_strb_i);
      end else if (ahb_phase_issued_q) begin
        haddr_o = write_addr_q;
        hsize_o = write_size_q;
      end
    end
    if (state_q == Idle) begin
      if (aw_valid_i && (int'(b_count_q) < WriteResponseDepth)) aw_ready_o = 1'b1;
      else if (ar_valid_i &&
               ((int'(r_count_q) + int'(ar_len_i) + 1) <= ReadResponseDepth))
        ar_ready_o = 1'b1;
    end else if (state_q == WriteData) begin
      // Capture AXI WDATA while the AHB address phase is outstanding.  AHB
      // may insert wait states after HTRANS is accepted; waiting for HREADY
      // here would leave the eventual data phase with the old hwdata_q.
      w_ready_o = !ahb_phase_issued_q &&
                  (write_error_q ||
                   (w_valid_i && (!write_strobe_legal(w_strb_i, addr_q, size_q) ||
                                  (w_last_i != (beats_q == 0)))) ||
                   w_valid_i);
      if (!write_error_q &&
          (ahb_phase_issued_q || (w_valid_i && write_strobe_legal(w_strb_i, addr_q, size_q) &&
                                  (w_last_i == (beats_q == 0))))) begin
        if (!ahb_phase_issued_q || !hready_i) htrans_o = 2'b10;
      end
    end else if (state_q == ReadTransfer) begin
      if (!read_error_q && (!ahb_phase_issued_q || !hready_i)) begin
        if (int'(r_count_q) < ReadResponseDepth) htrans_o = 2'b10;
      end
    end
  end

  always_comb begin
    b_push_c = 1'b0; b_push_id_c = id_q;
    b_push_resp_c = write_error_q ? RespSlvErr : RespOkay;
    r_push_c = 1'b0; r_push_id_c = id_q; r_push_data_c = '0;
    r_push_resp_c = read_error_q ? RespSlvErr : RespOkay;
    r_push_last_c = (beats_q == 0);
    if (state_q == WriteData) begin
      if (!ahb_phase_issued_q && w_valid_i && w_ready_o &&
          (write_error_q || !write_strobe_legal(w_strb_i, addr_q, size_q) ||
           (w_last_i != (beats_q == 0)))) begin
        if (w_last_i || (beats_q == 0)) begin
          b_push_c = 1'b1;
          b_push_resp_c = RespSlvErr;
        end
      end else if (ahb_phase_issued_q && hready_i && (beats_q == 0 || wlast_q)) begin
`ifdef OCN_AXI_AHB_BUFFERED_DEBUG
        if (hresp_i)
          $display("OCN_AXI_AHB_HRESP_ERROR t=%0t id=%0h addr=%08h size=%0d data=%08h",
                   $time, id_q, addr_q, size_q, hwdata_q);
`endif
        b_push_c = 1'b1;
        b_push_resp_c = hresp_i ? RespSlvErr : RespOkay;
      end
    end else if (state_q == ReadTransfer) begin
      if (read_error_q && (int'(r_count_q) < ReadResponseDepth)) begin
        r_push_c = 1'b1;
      end else if (!read_error_q && ahb_phase_issued_q && hready_i) begin
        r_push_c = 1'b1;
        r_push_data_c = hrdata_i;
        r_push_resp_c = hresp_i ? RespSlvErr : RespOkay;
      end
    end
    b_pop_c = b_valid_o && b_ready_i;
    r_pop_c = r_valid_o && r_ready_i;
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q <= Idle; addr_q <= '0; beats_q <= '0; size_q <= '0; id_q <= '0;
      write_error_q <= 1'b0; read_error_q <= 1'b0; ahb_phase_issued_q <= 1'b0;
      hwdata_q <= '0; write_addr_q <= '0; write_size_q <= '0; wlast_q <= 1'b0;
      b_wr_ptr_q <= '0; b_rd_ptr_q <= '0; b_count_q <= '0;
      r_wr_ptr_q <= '0; r_rd_ptr_q <= '0; r_count_q <= '0; r_present_bubble_q <= 1'b0;
    end else begin
      if (b_push_c) begin
`ifdef OCN_AXI_AHB_BUFFERED_DEBUG
        $display("OCN_AXI_AHB_B_PUSH t=%0t id=%0h resp=%0h count=%0d", $time, b_push_id_c, b_push_resp_c, b_count_q);
`endif
        b_id_mem[b_wr_ptr_q] <= b_push_id_c;
        b_resp_mem[b_wr_ptr_q] <= b_push_resp_c;
        b_wr_ptr_q <= b_wr_ptr_q + 1'b1;
      end
      if (b_pop_c) begin
`ifdef OCN_AXI_AHB_BUFFERED_DEBUG
        $display("OCN_AXI_AHB_B_POP t=%0t id=%0h resp=%0h count=%0d", $time, b_id_o, b_resp_o, b_count_q);
`endif
        b_rd_ptr_q <= b_rd_ptr_q + 1'b1;
      end
      case ({b_push_c, b_pop_c})
        2'b10: b_count_q <= b_count_q + 1'b1;
        2'b01: b_count_q <= b_count_q - 1'b1;
        default: ;
      endcase
      if (r_push_c) begin
`ifdef OCN_AXI_AHB_BUFFERED_DEBUG
        $display("OCN_AXI_AHB_R_PUSH t=%0t id=%0h resp=%0h last=%b count=%0d", $time, r_push_id_c, r_push_resp_c, r_push_last_c, r_count_q);
`endif
        r_id_mem[r_wr_ptr_q] <= r_push_id_c;
        r_data_mem[r_wr_ptr_q] <= r_push_data_c;
        r_resp_mem[r_wr_ptr_q] <= r_push_resp_c;
        r_last_mem[r_wr_ptr_q] <= r_push_last_c;
        r_wr_ptr_q <= r_wr_ptr_q + 1'b1;
      end
      if (r_pop_c) begin
`ifdef OCN_AXI_AHB_BUFFERED_DEBUG
        $display("OCN_AXI_AHB_R_POP t=%0t id=%0h resp=%0h last=%b count=%0d", $time, r_id_o, r_resp_o, r_last_o, r_count_q);
`endif
        r_rd_ptr_q <= r_rd_ptr_q + 1'b1;
        r_present_bubble_q <= 1'b1;
      end
      else r_present_bubble_q <= 1'b0;
      case ({r_push_c, r_pop_c})
        2'b10: r_count_q <= r_count_q + 1'b1;
        2'b01: r_count_q <= r_count_q - 1'b1;
        default: ;
      endcase

      case (state_q)
        Idle: if (aw_valid_i && aw_ready_o) begin
          addr_q <= aw_addr_i; beats_q <= aw_len_i; size_q <= aw_size_i; id_q <= aw_id_i;
          write_error_q <= !supported_write(aw_burst_i, aw_size_i, aw_addr_i, aw_atop_i);
          ahb_phase_issued_q <= 1'b0; state_q <= WriteData;
        end else if (ar_valid_i && ar_ready_o) begin
          addr_q <= ar_addr_i; beats_q <= ar_len_i; size_q <= ar_size_i; id_q <= ar_id_i;
          read_error_q <= !supported_burst(ar_burst_i, ar_size_i, ar_addr_i);
          ahb_phase_issued_q <= 1'b0; state_q <= ReadTransfer;
        end
        WriteData: if (!ahb_phase_issued_q) begin
          if (w_valid_i && w_ready_o) begin
            if (write_error_q || !write_strobe_legal(w_strb_i, addr_q, size_q) ||
                (w_last_i != (beats_q == 0))) begin
`ifdef OCN_AXI_AHB_BUFFERED_DEBUG
              $display("OCN_AXI_AHB_WRITE_REJECT t=%0t id=%0h addr=%08h size=%0d strb=%0h last=%0b beats=%0d attr_error=%0b",
                       $time, id_q, addr_q, size_q, w_strb_i, w_last_i, beats_q, write_error_q);
`endif
              write_error_q <= 1'b1;
              if (w_last_i || (beats_q == 0)) state_q <= Idle;
            end else begin
              hwdata_q <= w_data_i;
              write_addr_q <= write_ahb_addr(addr_q, w_strb_i, size_q);
              write_size_q <= strobe_size(w_strb_i);
              wlast_q <= w_last_i; ahb_phase_issued_q <= 1'b1;
            end
          end
        end else if (hready_i) begin
          ahb_phase_issued_q <= 1'b0;
          if (beats_q == 0 || wlast_q) state_q <= Idle;
          else begin addr_q <= addr_q + (1 << size_q); beats_q <= beats_q - 1'b1; end
        end
        ReadTransfer: if (read_error_q) begin
          if (r_push_c) begin
            if (beats_q == 0) state_q <= Idle;
            else begin addr_q <= addr_q + (1 << size_q); beats_q <= beats_q - 1'b1; end
          end
        end else if (!ahb_phase_issued_q) begin
          if (int'(r_count_q) < ReadResponseDepth) ahb_phase_issued_q <= 1'b1;
        end else if (hready_i) begin
          ahb_phase_issued_q <= 1'b0;
          if (beats_q == 0) state_q <= Idle;
          else begin addr_q <= addr_q + (1 << size_q); beats_q <= beats_q - 1'b1; end
        end
        default: state_q <= Idle;
      endcase
    end
  end
endmodule
