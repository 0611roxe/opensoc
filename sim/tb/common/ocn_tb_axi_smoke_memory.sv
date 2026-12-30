module ocn_tb_axi_smoke_memory #(
  parameter int unsigned MemWords = 65536
) (
  input logic clk_i,
  input logic rst_ni,
  AXI_BUS.Slave axi
);
  ocn_tb_axi_burst_memory #(.MemWords(MemWords), .ErrorAddressMask('0)) i_memory (
    .clk_i, .rst_ni, .axi,
    .last_aw_len_o(), .last_ar_len_o(), .last_aw_cache_o(), .last_aw_prot_o(),
    .last_ar_cache_o(), .last_ar_prot_o(), .write_burst_count_o(), .read_burst_count_o(),
    .write_beat_count_o(), .read_beat_count_o(), .error_enable_i(1'b0),
    .error_address_i('0), .error_address_mask_i('0), .stall_override_enable_i(1'b0),
    .stall_cycles_i('0), .wait_enable_i(1'b0), .wait_address_i('0),
    .wait_address_mask_i('0), .wait_cycles_i('0), .b_delay_enable_i(1'b0),
    .b_delay_cycles_i('0), .force_b_id_enable_i(1'b0), .force_b_id_i('0),
    .force_r_last_enable_i(1'b0), .force_r_last_value_i(1'b0),
    .force_r_id_enable_i(1'b0), .force_r_id_i('0), .random_wait_enable_i(1'b0),
    .random_wait_seed_i(32'h1), .random_wait_mode_i('0), .rlast_fault_mode_i('0)
  );
endmodule
