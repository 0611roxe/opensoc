`include "axi/assign.svh"
`include "axi/typedef.svh"

// Interface wrapper around PULP's transaction-aware AXI error responder.
module ocn_axi_err_slv #(
  parameter int unsigned IdWidth = 4,
  parameter int unsigned AddrWidth = 32,
  parameter int unsigned DataWidth = 32,
  parameter int unsigned UserWidth = 1,
  parameter int unsigned MaxTransactions = 4,
  parameter logic [31:0] ErrorData = 32'hbadc_ab1e
) (
  input logic clk_i,
  input logic rst_ni,
  AXI_BUS.Slave axi
);
  typedef logic [IdWidth-1:0] id_t;
  typedef logic [AddrWidth-1:0] addr_t;
  typedef logic [DataWidth-1:0] data_t;
  typedef logic [DataWidth/8-1:0] strb_t;
  typedef logic [UserWidth-1:0] user_t;
  `AXI_TYPEDEF_AW_CHAN_T(aw_chan_t, addr_t, id_t, user_t)
  `AXI_TYPEDEF_W_CHAN_T(w_chan_t, data_t, strb_t, user_t)
  `AXI_TYPEDEF_B_CHAN_T(b_chan_t, id_t, user_t)
  `AXI_TYPEDEF_AR_CHAN_T(ar_chan_t, addr_t, id_t, user_t)
  `AXI_TYPEDEF_R_CHAN_T(r_chan_t, data_t, id_t, user_t)
  `AXI_TYPEDEF_REQ_T(req_t, aw_chan_t, w_chan_t, ar_chan_t)
  `AXI_TYPEDEF_RESP_T(resp_t, b_chan_t, r_chan_t)

  req_t req;
  resp_t resp;
  `AXI_ASSIGN_TO_REQ(req, axi)
  `AXI_ASSIGN_FROM_RESP(axi, resp)

  axi_err_slv #(
    .AxiIdWidth(IdWidth),
    .axi_req_t(req_t),
    .axi_resp_t(resp_t),
    .Resp(axi_pkg::RESP_DECERR),
    .RespWidth(32),
    .RespData(ErrorData),
    .ATOPs(1'b0),
    .MaxTrans(MaxTransactions)
  ) i_axi_err_slv (
    .clk_i(clk_i),
    .rst_ni(rst_ni),
    .test_i(1'b0),
    .slv_req_i(req),
    .slv_resp_o(resp)
  );
endmodule
