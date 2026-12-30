// Source-domain transaction accounting for cfg apply-on-idle integration.
module ocn_axi_master_status #(
  parameter int unsigned CounterWidth = 16,
  // Kept at 32 in every product composition. A smaller value is useful only
  // for modulo-counter verification without issuing 2^32 AXI responses.
  parameter int unsigned DecerrCountWidth = 32
) (
  input logic clk_i,
  input logic rst_ni,
  input logic counter_clear_i,
  input logic aw_valid_i,
  input logic aw_ready_i,
  input logic b_valid_i,
  input logic b_ready_i,
  input axi_pkg::resp_t b_resp_i,
  input logic ar_valid_i,
  input logic ar_ready_i,
  input logic r_valid_i,
  input logic r_ready_i,
  input logic r_last_i,
  input axi_pkg::resp_t r_resp_i,
  output logic idle_o,
  output logic [31:0] decerr_count_o
);
  logic [CounterWidth-1:0] write_outstanding_q;
  logic [CounterWidth-1:0] read_outstanding_q;
  logic [DecerrCountWidth-1:0] decerr_count_q;
  logic aw_fire, b_fire, ar_fire, rlast_fire;

  assign aw_fire = aw_valid_i && aw_ready_i;
  assign b_fire = b_valid_i && b_ready_i;
  assign ar_fire = ar_valid_i && ar_ready_i;
  assign rlast_fire = r_valid_i && r_ready_i && r_last_i;
  assign idle_o = (write_outstanding_q == 0) && (read_outstanding_q == 0);
  always_comb begin
    decerr_count_o = '0;
    decerr_count_o[DecerrCountWidth-1:0] = decerr_count_q;
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      write_outstanding_q <= '0;
      read_outstanding_q <= '0;
      decerr_count_q <= '0;
    end else begin
      case ({aw_fire, b_fire})
        2'b10: write_outstanding_q <= write_outstanding_q + 1'b1;
        2'b01: write_outstanding_q <= write_outstanding_q - 1'b1;
        default: ;
      endcase
      case ({ar_fire, rlast_fire})
        2'b10: read_outstanding_q <= read_outstanding_q + 1'b1;
        2'b01: read_outstanding_q <= read_outstanding_q - 1'b1;
        default: ;
      endcase
      if (counter_clear_i) begin
        decerr_count_q <= '0;
      end else begin
        case ({b_fire && b_resp_i == axi_pkg::RESP_DECERR,
               rlast_fire && r_resp_i == axi_pkg::RESP_DECERR})
          2'b10, 2'b01: decerr_count_q <= decerr_count_q + 1'b1;
          2'b11: decerr_count_q <= decerr_count_q + DecerrCountWidth'(2);
          default: ;
        endcase
      end
    end
  end

`ifndef SYNTHESIS
  initial begin
    if (DecerrCountWidth == 0 || DecerrCountWidth > 32)
      $fatal(1, "ocn_axi_master_status DecerrCountWidth must be 1..32");
  end
`endif
endmodule
