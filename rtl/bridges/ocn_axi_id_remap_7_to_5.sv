// Optional strict target-ID profile.
//
// Normal OCN composition preserves source isolation by presenting
// {source_tag, local_id} as a seven-bit target-side AXI ID.  Instantiate this
// wrapper only for targets that are physically restricted to five ID bits.
// PULP's remap table stalls AW/AR when all 32 target IDs are allocated and
// restores the original seven-bit ID on B/R.
module ocn_axi_id_remap_7_to_5 #(
  parameter int unsigned AddrWidth = 32,
  parameter int unsigned DataWidth = 64,
  parameter int unsigned UserWidth = 1,
  parameter int unsigned MaxUniqueIds = 32,
  parameter int unsigned MaxTxnsPerId = 1
) (
  input logic clk_i,
  input logic rst_ni,
  AXI_BUS.Slave axi7,
  AXI_BUS.Master axi5
);
  ocn_axi_id_remap #(
    .InIdWidth(7),
    .OutIdWidth(5),
    .AddrWidth(AddrWidth),
    .DataWidth(DataWidth),
    .UserWidth(UserWidth),
    .MaxUniqueIds(MaxUniqueIds),
    .MaxTxnsPerId(MaxTxnsPerId)
  ) i_id_remap (
    .clk_i,
    .rst_ni,
    .axi_in(axi7),
    .axi_out(axi5)
  );
endmodule
