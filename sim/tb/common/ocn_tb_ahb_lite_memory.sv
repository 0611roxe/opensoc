// Simulation wrapper for the AHB-Lite subordinate
// responder used by the local VIP tests.
module ocn_tb_ahb_lite_memory #(
  parameter int unsigned MemWords = 256,
  parameter logic [31:0] ErrorAddressMask = 32'h0000_1000
) (
  input logic clk_i,
  input logic rst_ni,
  OCN_AHB_LITE.Slave ahb,
  output int unsigned transfer_count_o,
  output logic wait_seen_o
);
  ocn_vivado_ahb_lite_slave_responder #(
    .MemWords(MemWords),
    .DefaultWaitCycles(1),
    .ExtraWaitCycles(1),
    .StallAddressBit(3),
    .ErrorAddressMask(ErrorAddressMask)
  ) responder (
    .clk_i(clk_i),
    .rst_ni(rst_ni),
    .ahb(ahb),
    .transfer_count_o(transfer_count_o),
    .wait_seen_o(wait_seen_o),
    .error_enable_i(1'b0),
    .error_address_i('0),
    .error_address_mask_i('0),
    .wait_enable_i(1'b0),
    .wait_address_i('0),
    .wait_address_mask_i('0),
    .wait_cycles_i('0),
    .random_wait_enable_i(1'b0),
    .random_wait_seed_i(32'h1),
    .random_wait_mode_i('0)
  );
endmodule
