// Stateful AXI ID remapping for a target whose native ID is narrower than the
// fabric ID. The PULP remap table backpressures new AW/AR requests when all
// target IDs are allocated and restores the complete fabric ID on B/R.
module ocn_axi_id_remap #(
  parameter int unsigned InIdWidth = 7,
  parameter int unsigned OutIdWidth = 5,
  parameter int unsigned AddrWidth = 32,
  parameter int unsigned DataWidth = 64,
  parameter int unsigned UserWidth = 1,
  parameter int unsigned MaxUniqueIds = 32,
  parameter int unsigned MaxTxnsPerId = 1
) (
  input logic clk_i,
  input logic rst_ni,
  AXI_BUS.Slave axi_in,
  AXI_BUS.Master axi_out
);
  initial begin
    if (OutIdWidth >= InIdWidth)
      $fatal(1, "ocn_axi_id_remap requires OutIdWidth < InIdWidth");
    if (MaxUniqueIds > (2 ** OutIdWidth))
      $fatal(1, "ocn_axi_id_remap MaxUniqueIds exceeds the target ID space");
  end

  axi_id_remap_intf #(
    .AXI_SLV_PORT_ID_WIDTH(InIdWidth),
    .AXI_SLV_PORT_MAX_UNIQ_IDS(MaxUniqueIds),
    .AXI_MAX_TXNS_PER_ID(MaxTxnsPerId),
    .AXI_MST_PORT_ID_WIDTH(OutIdWidth),
    .AXI_ADDR_WIDTH(AddrWidth),
    .AXI_DATA_WIDTH(DataWidth),
    .AXI_USER_WIDTH(UserWidth)
  ) i_id_remap (
    .clk_i,
    .rst_ni,
    .slv(axi_in),
    .mst(axi_out)
  );
endmodule
