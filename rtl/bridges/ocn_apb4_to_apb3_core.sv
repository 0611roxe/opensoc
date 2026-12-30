// Scalar implementation shared by the interface wrapper and formal proof.
// APB3 has no byte strobes, so an APB4 partial write is completed locally
// with PSLVERR and must not assert APB3 PSEL/PENABLE.
module ocn_apb4_to_apb3_core #(
  parameter int unsigned AddrWidth = 32,
  parameter int unsigned DataWidth = 32
) (
  input  logic                     apb4_psel_i,
  input  logic                     apb4_penable_i,
  input  logic                     apb4_pwrite_i,
  input  logic [AddrWidth-1:0]     apb4_paddr_i,
  input  logic [DataWidth-1:0]     apb4_pwdata_i,
  input  logic [DataWidth/8-1:0]   apb4_pstrb_i,
  output logic                     apb4_pready_o,
  output logic [DataWidth-1:0]     apb4_prdata_o,
  output logic                     apb4_pslverr_o,
  output logic [AddrWidth-1:0]     apb3_paddr_o,
  output logic                     apb3_psel_o,
  output logic                     apb3_penable_o,
  output logic                     apb3_pwrite_o,
  output logic [DataWidth-1:0]     apb3_pwdata_o,
  input  logic                     apb3_pready_i,
  input  logic [DataWidth-1:0]     apb3_prdata_i,
  input  logic                     apb3_pslverr_i
);
  logic partial_write;

  assign partial_write = apb4_psel_i && apb4_pwrite_i && (apb4_pstrb_i != '1);
  assign apb3_paddr_o = apb4_paddr_i;
  assign apb3_psel_o = apb4_psel_i && !partial_write;
  assign apb3_penable_o = apb4_penable_i && !partial_write;
  assign apb3_pwrite_o = apb4_pwrite_i;
  assign apb3_pwdata_o = apb4_pwdata_i;

  assign apb4_pready_o = partial_write ? apb4_penable_i : apb3_pready_i;
  assign apb4_prdata_o = partial_write ? '0 : apb3_prdata_i;
  assign apb4_pslverr_o = partial_write ? apb4_penable_i : apb3_pslverr_i;
endmodule
