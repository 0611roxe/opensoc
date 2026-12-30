// APB4 to APB3 adaptation with an explicit safe-write policy. APB3 cannot
// represent byte strobes, so partial APB4 writes are rejected locally.
module ocn_apb4_to_apb3 #(
  parameter int unsigned AddrWidth = 32,
  parameter int unsigned DataWidth = 32
) (
  APB.Slave apb4,
  OCN_APB3.Master apb3
);
  ocn_apb4_to_apb3_core #(.AddrWidth(AddrWidth), .DataWidth(DataWidth)) i_core (
    .apb4_psel_i(apb4.psel), .apb4_penable_i(apb4.penable),
    .apb4_pwrite_i(apb4.pwrite), .apb4_paddr_i(apb4.paddr),
    .apb4_pwdata_i(apb4.pwdata), .apb4_pstrb_i(apb4.pstrb),
    .apb4_pready_o(apb4.pready), .apb4_prdata_o(apb4.prdata),
    .apb4_pslverr_o(apb4.pslverr), .apb3_paddr_o(apb3.paddr),
    .apb3_psel_o(apb3.psel), .apb3_penable_o(apb3.penable),
    .apb3_pwrite_o(apb3.pwrite), .apb3_pwdata_o(apb3.pwdata),
    .apb3_pready_i(apb3.pready), .apb3_prdata_i(apb3.prdata),
    .apb3_pslverr_i(apb3.pslverr)
  );
endmodule
