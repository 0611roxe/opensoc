// Exercise the verification logic without a bus implementation or firmware.
module socgen_checker_test;
  logic [1:0][31:0] accepted, completed, outstanding, errors, decerr;
  logic [1:0] overflow;
  logic [31:0] mailbox_value, master, reason, finish_reason;
  logic pending, observation_error, idle, metric_error, score_error, passed, failed;

  socgen_tb_master_scoreboard #(.NumMasters(2)) scoreboard (
    .accepted_i(accepted), .completed_i(completed), .outstanding_i(outstanding),
    .response_error_i(errors), .decerr_i(decerr), .overflow_i(overflow),
    .min_accepted_i({2{32'd1}}), .min_completed_i({2{32'd1}}),
    .max_response_errors_i('0), .max_decerr_i('0),
    .failure_o(score_error), .failure_master_o(master), .failure_reason_o(reason)
  );
  socgen_tb_finish_checker finish_checker (
    .mailbox_i(mailbox_value), .pass_value_i(32'd1), .fail_value_i(32'd2),
    .outstanding_i(pending), .observation_failure_i(observation_error),
    .fabric_idle_i(idle), .metric_failure_i(metric_error),
    .master_scoreboard_failure_i(score_error), .pass_o(passed),
    .failure_o(failed), .failure_reason_o(finish_reason)
  );

  task automatic check_result(input logic expect_pass, input int unsigned finish_code,
                              input int unsigned score_code, input int unsigned score_master);
    #1;
    if (passed !== expect_pass || failed !== (finish_code != 0) || finish_reason !== finish_code ||
        score_error !== (score_code != 0) || reason !== score_code || master !== score_master)
      $fatal(1, "unexpected finish pass=%b failure=%b code=%0d scoreboard=%b code=%0d master=%0d",
             passed, failed, finish_reason, score_error, reason, master);
  endtask

  initial begin
    accepted = {2{32'd1}}; completed = accepted; outstanding = '0;
    errors = '0; decerr = '0; overflow = '0;
    pending = 0; observation_error = 0; idle = 1; metric_error = 0;
    mailbox_value = 0; check_result(0, 0, 0, 0);
    mailbox_value = 2; check_result(0, 1, 0, 0);
    mailbox_value = 1; check_result(1, 0, 0, 0);
    pending = 1; check_result(0, 2, 0, 0); pending = 0;
    observation_error = 1; check_result(0, 3, 0, 0); observation_error = 0;
    idle = 0; check_result(0, 4, 0, 0); idle = 1;
    metric_error = 1; check_result(0, 4, 0, 0); metric_error = 0;
    accepted[1] = 0; check_result(0, 5, 1, 1); accepted[1] = 1;
    completed[1] = 0; check_result(0, 5, 2, 1); completed[1] = 1;
    accepted[1] = 2; check_result(0, 5, 3, 1); accepted[1] = 1;
    outstanding[1] = 1; check_result(0, 5, 4, 1); outstanding[1] = 0;
    overflow[1] = 1; check_result(0, 5, 5, 1); overflow[1] = 0;
    errors[1] = 1; check_result(0, 5, 6, 1); errors[1] = 0;
    decerr[1] = 1; check_result(0, 5, 7, 1);
    overflow[0] = 1; check_result(0, 5, 5, 0);
    overflow = '0; decerr = '0; check_result(1, 0, 0, 0);
    $display("SOCGEN_CHECKER_PASS cases=16 masters=2");
    $finish;
  end
endmodule
