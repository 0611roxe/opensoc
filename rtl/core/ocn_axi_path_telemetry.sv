// Passive AXI transaction and congestion accounting. Command/response wait
// counters use channel-cycles: AW, W and AR (or B and R) may each contribute
// one count in the same clock cycle.
module ocn_axi_path_telemetry #(
  parameter int unsigned CounterWidth = 32
) (
  input  logic clk_i,
  input  logic rst_ni,
  input  logic counter_clear_i,
  AXI_BUS.Monitor axi,
  output logic [31:0] accepted_count_o,
  output logic [31:0] completed_count_o,
  output logic [31:0] outstanding_o,
  output logic [31:0] outstanding_hwm_o,
  output logic [31:0] outstanding_cycles_o,
  output logic [31:0] command_stall_cycles_o,
  output logic [31:0] response_stall_cycles_o,
  output logic [31:0] command_wait_cycles_o,
  output logic [31:0] command_wait_max_o,
  output logic [31:0] max_service_gap_o,
  output logic [31:0] response_error_count_o,
  output logic [7:0][31:0] command_wait_histogram_o,
  output logic overflow_sticky_o
);
  localparam logic [CounterWidth-1:0] CounterMax = {CounterWidth{1'b1}};

  logic [CounterWidth-1:0] accepted_q, completed_q, response_error_q;
  logic [CounterWidth-1:0] outstanding_q, outstanding_hwm_q;
  logic [CounterWidth-1:0] outstanding_cycles_q;
  logic [CounterWidth-1:0] command_stall_cycles_q, response_stall_cycles_q;
  logic [CounterWidth-1:0] command_wait_cycles_q, command_wait_max_q;
  logic [CounterWidth-1:0] service_gap_q, max_service_gap_q;
  logic [CounterWidth-1:0] aw_wait_q, ar_wait_q;
  logic [7:0][CounterWidth-1:0] command_wait_histogram_q;
  logic [1:0] accepted_inc, completed_inc, response_stall_inc;
  logic [1:0] command_stall_inc;
  logic [CounterWidth:0] accepted_addend, completed_addend;
  logic [CounterWidth:0] response_error_addend;
  logic [CounterWidth:0] command_stall_addend, response_stall_addend;
  logic [CounterWidth:0] command_wait_addend;
  logic [CounterWidth:0] outstanding_addend;
  logic [CounterWidth:0] outstanding_next_ext;
  logic [CounterWidth-1:0] outstanding_next;
  logic outstanding_underflow;
  logic [2:0] aw_wait_bin, ar_wait_bin;
  logic [7:0][1:0] histogram_inc;
  logic command_pending, command_accepted;

  function automatic logic [2:0] wait_bin(input logic [CounterWidth-1:0] wait_cycles);
    begin
      if (wait_cycles == 0) wait_bin = 3'd0;
      else if (wait_cycles <= 3) wait_bin = 3'd1;
      else if (wait_cycles <= 7) wait_bin = 3'd2;
      else if (wait_cycles <= 15) wait_bin = 3'd3;
      else if (wait_cycles <= 31) wait_bin = 3'd4;
      else if (wait_cycles <= 63) wait_bin = 3'd5;
      else if (wait_cycles <= 255) wait_bin = 3'd6;
      else wait_bin = 3'd7;
    end
  endfunction

  function automatic logic [CounterWidth-1:0] saturating_add(
    input logic [CounterWidth-1:0] current,
    input logic [CounterWidth:0] increment
  );
    logic [CounterWidth:0] sum;
    begin
      sum = {1'b0, current} + increment;
      saturating_add = (sum[CounterWidth] || (sum[CounterWidth-1:0] < current)) ? CounterMax :
                                                                                 sum[CounterWidth-1:0];
    end
  endfunction

  function automatic logic add_overflows(
    input logic [CounterWidth-1:0] current,
    input logic [CounterWidth:0] increment
  );
    logic [CounterWidth:0] sum;
    begin
      sum = {1'b0, current} + increment;
      add_overflows = sum[CounterWidth] || (sum[CounterWidth-1:0] < current);
    end
  endfunction

  assign accepted_inc = (axi.aw_valid && axi.aw_ready) + (axi.ar_valid && axi.ar_ready);
  assign completed_inc = (axi.b_valid && axi.b_ready) +
                         (axi.r_valid && axi.r_ready && axi.r_last);
  assign command_stall_inc = (axi.aw_valid && !axi.aw_ready) +
                             (axi.w_valid && !axi.w_ready) +
                             (axi.ar_valid && !axi.ar_ready);
  assign response_stall_inc = (axi.b_valid && !axi.b_ready) +
                              (axi.r_valid && !axi.r_ready);
  assign accepted_addend = {{(CounterWidth-1){1'b0}}, accepted_inc};
  assign completed_addend = {{(CounterWidth-1){1'b0}}, completed_inc};
  assign response_error_addend = {{CounterWidth{1'b0}},
    ((axi.b_valid && axi.b_ready && axi.b_resp[1]) ||
     (axi.r_valid && axi.r_ready && axi.r_last && axi.r_resp[1]))};
  assign command_stall_addend = {{(CounterWidth-1){1'b0}}, command_stall_inc};
  assign response_stall_addend = {{(CounterWidth-1){1'b0}}, response_stall_inc};
  assign command_wait_addend = {1'b0, ((axi.aw_valid && axi.aw_ready) ? aw_wait_q : '0)} +
                                {1'b0, ((axi.ar_valid && axi.ar_ready) ? ar_wait_q : '0)};
  assign outstanding_addend = {1'b0, outstanding_q};
  assign outstanding_underflow = (outstanding_addend + accepted_addend) < completed_addend;
  assign outstanding_next_ext = outstanding_underflow ? '0 :
                                (outstanding_addend + accepted_addend - completed_addend);
  assign outstanding_next = outstanding_next_ext[CounterWidth] ? CounterMax :
                                                                     outstanding_next_ext[CounterWidth-1:0];
  assign aw_wait_bin = wait_bin(aw_wait_q);
  assign ar_wait_bin = wait_bin(ar_wait_q);
  assign command_pending = axi.aw_valid || axi.ar_valid;
  assign command_accepted = |accepted_inc;

  always_comb begin
    histogram_inc = '0;
    if (axi.aw_valid && axi.aw_ready)
      histogram_inc[aw_wait_bin] = histogram_inc[aw_wait_bin] + 1'b1;
    if (axi.ar_valid && axi.ar_ready)
      histogram_inc[ar_wait_bin] = histogram_inc[ar_wait_bin] + 1'b1;
  end

  always_comb begin
    accepted_count_o = '0;
    completed_count_o = '0;
    outstanding_o = '0;
    outstanding_hwm_o = '0;
    outstanding_cycles_o = '0;
    command_stall_cycles_o = '0;
    response_stall_cycles_o = '0;
    command_wait_cycles_o = '0;
    command_wait_max_o = '0;
    max_service_gap_o = '0;
    response_error_count_o = '0;
    command_wait_histogram_o = '0;
    accepted_count_o[CounterWidth-1:0] = accepted_q;
    completed_count_o[CounterWidth-1:0] = completed_q;
    outstanding_o[CounterWidth-1:0] = outstanding_q;
    outstanding_hwm_o[CounterWidth-1:0] = outstanding_hwm_q;
    outstanding_cycles_o[CounterWidth-1:0] = outstanding_cycles_q;
    command_stall_cycles_o[CounterWidth-1:0] = command_stall_cycles_q;
    response_stall_cycles_o[CounterWidth-1:0] = response_stall_cycles_q;
    command_wait_cycles_o[CounterWidth-1:0] = command_wait_cycles_q;
    command_wait_max_o[CounterWidth-1:0] = command_wait_max_q;
    max_service_gap_o[CounterWidth-1:0] = max_service_gap_q;
    response_error_count_o[CounterWidth-1:0] = response_error_q;
    for (int bin = 0; bin < 8; bin++)
      command_wait_histogram_o[bin][CounterWidth-1:0] = command_wait_histogram_q[bin];
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      accepted_q <= '0;
      completed_q <= '0;
      response_error_q <= '0;
      outstanding_q <= '0;
      outstanding_hwm_q <= '0;
      outstanding_cycles_q <= '0;
      command_stall_cycles_q <= '0;
      response_stall_cycles_q <= '0;
      command_wait_cycles_q <= '0;
      command_wait_max_q <= '0;
      service_gap_q <= '0;
      max_service_gap_q <= '0;
      aw_wait_q <= '0;
      ar_wait_q <= '0;
      command_wait_histogram_q <= '0;
      overflow_sticky_o <= 1'b0;
    end else begin
      outstanding_q <= outstanding_next;
      if (counter_clear_i) begin
        aw_wait_q <= '0;
        ar_wait_q <= '0;
        service_gap_q <= '0;
      end else begin
        if (!axi.aw_valid || axi.aw_ready)
          aw_wait_q <= '0;
        else
          aw_wait_q <= saturating_add(aw_wait_q, {{CounterWidth{1'b0}}, 1'b1});
        if (!axi.ar_valid || axi.ar_ready)
          ar_wait_q <= '0;
        else
          ar_wait_q <= saturating_add(ar_wait_q, {{CounterWidth{1'b0}}, 1'b1});
        if (!command_pending || command_accepted)
          service_gap_q <= '0;
        else
          service_gap_q <= saturating_add(service_gap_q, {{CounterWidth{1'b0}}, 1'b1});
      end
      if (counter_clear_i) begin
        accepted_q <= '0;
        completed_q <= '0;
        response_error_q <= '0;
        outstanding_hwm_q <= outstanding_next;
        outstanding_cycles_q <= '0;
        command_stall_cycles_q <= '0;
        response_stall_cycles_q <= '0;
        command_wait_cycles_q <= '0;
        command_wait_max_q <= '0;
        max_service_gap_q <= '0;
        command_wait_histogram_q <= '0;
        overflow_sticky_o <= 1'b0;
      end else begin
        accepted_q <= saturating_add(accepted_q, accepted_addend);
        completed_q <= saturating_add(completed_q, completed_addend);
        response_error_q <= saturating_add(response_error_q, response_error_addend);
        outstanding_cycles_q <= saturating_add(outstanding_cycles_q, outstanding_addend);
        command_stall_cycles_q <= saturating_add(command_stall_cycles_q, command_stall_addend);
        response_stall_cycles_q <= saturating_add(response_stall_cycles_q, response_stall_addend);
        command_wait_cycles_q <= saturating_add(command_wait_cycles_q, command_wait_addend);
        for (int bin = 0; bin < 8; bin++)
          command_wait_histogram_q[bin] <= saturating_add(
              command_wait_histogram_q[bin], {{(CounterWidth-1){1'b0}}, histogram_inc[bin]});
        if ((aw_wait_q > command_wait_max_q) || (ar_wait_q > command_wait_max_q))
          command_wait_max_q <= (aw_wait_q > ar_wait_q) ? aw_wait_q : ar_wait_q;
        if (service_gap_q > max_service_gap_q) max_service_gap_q <= service_gap_q;
        if (outstanding_next > outstanding_hwm_q)
          outstanding_hwm_q <= outstanding_next;
        if (add_overflows(accepted_q, accepted_addend) ||
            add_overflows(completed_q, completed_addend) ||
            add_overflows(response_error_q, response_error_addend) ||
            add_overflows(outstanding_cycles_q, outstanding_addend) ||
            add_overflows(command_stall_cycles_q, command_stall_addend) ||
            add_overflows(response_stall_cycles_q, response_stall_addend) ||
            add_overflows(command_wait_cycles_q, command_wait_addend) ||
            (axi.aw_valid && !axi.aw_ready && aw_wait_q == CounterMax) ||
            (axi.ar_valid && !axi.ar_ready && ar_wait_q == CounterMax) ||
            (command_pending && !command_accepted && service_gap_q == CounterMax) ||
            outstanding_next_ext[CounterWidth] || outstanding_underflow)
          overflow_sticky_o <= 1'b1;
        for (int bin = 0; bin < 8; bin++) begin
          if (add_overflows(command_wait_histogram_q[bin],
                            {{(CounterWidth-1){1'b0}}, histogram_inc[bin]}))
            overflow_sticky_o <= 1'b1;
        end
      end
    end
  end

`ifndef SYNTHESIS
  initial begin
    if (CounterWidth == 0 || CounterWidth > 32)
      $fatal(1, "ocn_axi_path_telemetry CounterWidth must be 1..32");
  end
`endif
endmodule
