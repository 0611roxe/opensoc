// Shared simulator-independent completion checker for generated simple SoCs.
module socgen_tb_master_scoreboard #(
  parameter int unsigned NumMasters = 1
) (
  input logic [NumMasters-1:0][31:0] accepted_i,
  input logic [NumMasters-1:0][31:0] completed_i,
  input logic [NumMasters-1:0][31:0] outstanding_i,
  input logic [NumMasters-1:0][31:0] response_error_i,
  input logic [NumMasters-1:0][31:0] decerr_i,
  input logic [NumMasters-1:0] overflow_i,
  input logic [NumMasters-1:0][31:0] min_accepted_i,
  input logic [NumMasters-1:0][31:0] min_completed_i,
  input logic [NumMasters-1:0][31:0] max_response_errors_i,
  input logic [NumMasters-1:0][31:0] max_decerr_i,
  output logic failure_o,
  output logic [31:0] failure_master_o,
  output logic [31:0] failure_reason_o
);
  always_comb begin
    failure_o = 1'b0;
    failure_master_o = '0;
    failure_reason_o = '0;
    for (int master = NumMasters - 1; master >= 0; master--) begin
      if (accepted_i[master] < min_accepted_i[master]) begin
        failure_o = 1'b1; failure_master_o = master; failure_reason_o = 1;
      end else if (completed_i[master] < min_completed_i[master]) begin
        failure_o = 1'b1; failure_master_o = master; failure_reason_o = 2;
      end else if (accepted_i[master] != completed_i[master]) begin
        failure_o = 1'b1; failure_master_o = master; failure_reason_o = 3;
      end else if (outstanding_i[master] != 0) begin
        failure_o = 1'b1; failure_master_o = master; failure_reason_o = 4;
      end else if (overflow_i[master]) begin
        failure_o = 1'b1; failure_master_o = master; failure_reason_o = 5;
      end else if (response_error_i[master] > max_response_errors_i[master]) begin
        failure_o = 1'b1; failure_master_o = master; failure_reason_o = 6;
      end else if (decerr_i[master] > max_decerr_i[master]) begin
        failure_o = 1'b1; failure_master_o = master; failure_reason_o = 7;
      end
    end
  end
endmodule
