// Shared final-state policy for generated firmware-boot simulations.
module socgen_tb_finish_checker (
  input logic [31:0] mailbox_i,
  input logic [31:0] pass_value_i,
  input logic [31:0] fail_value_i,
  input logic outstanding_i,
  input logic observation_failure_i,
  input logic fabric_idle_i,
  input logic metric_failure_i,
  input logic master_scoreboard_failure_i,
  output logic pass_o,
  output logic failure_o,
  output logic [31:0] failure_reason_o
);
  always_comb begin
    pass_o = 1'b0;
    failure_o = 1'b0;
    failure_reason_o = '0;
    if (mailbox_i == fail_value_i) begin
      failure_o = 1'b1; failure_reason_o = 1;
    end else if (mailbox_i == pass_value_i) begin
      if (outstanding_i) begin
        failure_o = 1'b1; failure_reason_o = 2;
      end else if (observation_failure_i) begin
        failure_o = 1'b1; failure_reason_o = 3;
      end else if (!fabric_idle_i || metric_failure_i) begin
        failure_o = 1'b1; failure_reason_o = 4;
      end else if (master_scoreboard_failure_i) begin
        failure_o = 1'b1; failure_reason_o = 5;
      end else begin
        pass_o = 1'b1;
      end
    end
  end
endmodule
