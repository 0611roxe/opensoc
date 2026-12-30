interface ocn_tb_axi_burst_memory_control;
  logic error_enable;
  logic [31:0] error_address;
  logic [31:0] error_address_mask;
  logic stall_override_enable;
  logic [7:0] stall_cycles;
endinterface
