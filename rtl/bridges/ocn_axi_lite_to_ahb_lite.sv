// Restricted AXI4-Lite to AHB-Lite output bridge. It supports aligned native
// width single transfers and one outstanding transaction; AXI bursts are not
// present on AXI4-Lite and are deliberately outside this bridge's contract.
module ocn_axi_lite_to_ahb_lite #(
  parameter int unsigned AddrWidth = 32,
  parameter int unsigned DataWidth = 32
) (
  input logic clk_i,
  input logic rst_ni,
  AXI_LITE.Slave axi_lite,
  OCN_AHB_LITE.Master ahb_lite
);
  typedef enum logic [1:0] {Idle, Transfer, WriteResponse, ReadResponse} state_t;
  state_t state_q;
  logic write_q;
  logic [AddrWidth-1:0] addr_q;
  logic [DataWidth-1:0] wdata_q;
  logic [DataWidth-1:0] rdata_q;
  axi_pkg::resp_t resp_q;

  always_comb begin
    axi_lite.aw_ready = 1'b0;
    axi_lite.w_ready = 1'b0;
    axi_lite.ar_ready = 1'b0;
    axi_lite.b_valid = 1'b0;
    axi_lite.b_resp = resp_q;
    axi_lite.r_valid = 1'b0;
    axi_lite.r_data = rdata_q;
    axi_lite.r_resp = resp_q;
    ahb_lite.haddr = addr_q;
    ahb_lite.htrans = 2'b00;
    ahb_lite.hburst = 3'b000;
    ahb_lite.hwrite = write_q;
    ahb_lite.hsize = $clog2(DataWidth/8);
    ahb_lite.hwdata = wdata_q;
    case (state_q)
      Idle: begin
        // Write address and data are accepted atomically to preserve AXI-Lite
        // ordering without adding separate write-data buffering.
        if (axi_lite.aw_valid && axi_lite.w_valid) begin
          axi_lite.aw_ready = 1'b1;
          axi_lite.w_ready = 1'b1;
        end else if (axi_lite.ar_valid) begin
          axi_lite.ar_ready = 1'b1;
        end
      end
      Transfer: ahb_lite.htrans = 2'b10; // NONSEQ
      WriteResponse: axi_lite.b_valid = 1'b1;
      ReadResponse: axi_lite.r_valid = 1'b1;
      default: ;
    endcase
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q <= Idle;
      write_q <= 1'b0;
      addr_q <= '0;
      wdata_q <= '0;
      rdata_q <= '0;
      resp_q <= axi_pkg::RESP_OKAY;
    end else begin
      case (state_q)
        Idle: begin
          if (axi_lite.aw_valid && axi_lite.w_valid) begin
            write_q <= 1'b1;
            addr_q <= axi_lite.aw_addr;
            wdata_q <= axi_lite.w_data;
            state_q <= Transfer;
          end else if (axi_lite.ar_valid) begin
            write_q <= 1'b0;
            addr_q <= axi_lite.ar_addr;
            state_q <= Transfer;
          end
        end
        Transfer: if (ahb_lite.hready) begin
          resp_q <= ahb_lite.hresp ? axi_pkg::RESP_SLVERR : axi_pkg::RESP_OKAY;
          rdata_q <= ahb_lite.hrdata;
          state_q <= write_q ? WriteResponse : ReadResponse;
        end
        WriteResponse: if (axi_lite.b_ready) state_q <= Idle;
        ReadResponse: if (axi_lite.r_ready) state_q <= Idle;
        default: state_q <= Idle;
      endcase
    end
  end
endmodule
