// Shared passive monitor for the external AXI memories in generated SoCs.
module socgen_tb_axi_monitor #(
  parameter int unsigned NumMasters = 1,
  parameter int unsigned LocalIdWidth = 1
) (
  input logic clk_i,
  input logic rst_ni,
  AXI_BUS.Monitor axi,
  output logic [NumMasters-1:0][31:0] accepted_by_master_o,
  output logic [31:0] id_error_count_o,
  output logic [31:0] command_wait_max_o
);
  logic [31:0] command_wait_q;

  function automatic int unsigned owner(input logic [axi.AXI_ID_WIDTH-1:0] id);
    return int'($unsigned(id) >> LocalIdWidth);
  endfunction

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      accepted_by_master_o <= '0;
      id_error_count_o <= '0;
      command_wait_q <= '0;
      command_wait_max_o <= '0;
    end else begin
      for (int unsigned master = 0; master < NumMasters; master++) begin
        accepted_by_master_o[master] <= accepted_by_master_o[master] +
          ((axi.aw_valid && axi.aw_ready && owner(axi.aw_id) == master) ? 1 : 0) +
          ((axi.ar_valid && axi.ar_ready && owner(axi.ar_id) == master) ? 1 : 0);
      end
      id_error_count_o <= id_error_count_o +
        ((axi.aw_valid && axi.aw_ready && owner(axi.aw_id) >= NumMasters) ? 1 : 0) +
        ((axi.ar_valid && axi.ar_ready && owner(axi.ar_id) >= NumMasters) ? 1 : 0) +
        ((axi.b_valid && axi.b_ready && owner(axi.b_id) >= NumMasters) ? 1 : 0) +
        ((axi.r_valid && axi.r_ready && owner(axi.r_id) >= NumMasters) ? 1 : 0);
      if ((axi.aw_valid && !axi.aw_ready) || (axi.ar_valid && !axi.ar_ready)) begin
        command_wait_q <= command_wait_q + 1;
        if (command_wait_q + 1 > command_wait_max_o)
          command_wait_max_o <= command_wait_q + 1;
      end else begin
        command_wait_q <= '0;
      end
    end
  end
endmodule
