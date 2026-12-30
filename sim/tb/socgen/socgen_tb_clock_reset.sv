// Shared simulator-independent clock and reset generators for generated SoCs.
module socgen_tb_clock #(
  parameter int unsigned ClockIndex = 0,
  parameter int unsigned PeriodNs = 10,
  parameter int unsigned PhaseNs = 0
) (
  output logic clk_o
);
  int unsigned period_ns;
  int unsigned phase_ns;
  int period_overridden;
  int phase_overridden;
  string period_argument;
  string phase_argument;

  initial begin : clock_process
    period_ns = PeriodNs;
    phase_ns = PhaseNs;
    period_argument = $sformatf("SOCGEN_CLOCK_%0d_PERIOD_NS=%%d", ClockIndex);
    phase_argument = $sformatf("SOCGEN_CLOCK_%0d_PHASE_NS=%%d", ClockIndex);
    period_overridden = $value$plusargs(period_argument, period_ns);
    phase_overridden = $value$plusargs(phase_argument, phase_ns);
    if ((period_overridden != 0) != (phase_overridden != 0))
      $fatal(1, "clock override requires period and phase index=%0d", ClockIndex);
    if (period_ns < 2 || period_ns[0] || phase_ns >= period_ns)
      $fatal(1, "invalid generated clock contract index=%0d period=%0d phase=%0d",
             ClockIndex, period_ns, phase_ns);
    if (period_overridden)
      $display("SOCGEN_CLOCK_OVERRIDE index=%0d period_ns=%0d phase_ns=%0d",
               ClockIndex, period_ns, phase_ns);
    clk_o = 1'b0;
    if (phase_ns != 0)
      #(phase_ns);
    forever #(period_ns / 2) clk_o = ~clk_o;
  end
endmodule

module socgen_tb_reset_sequencer #(
  parameter int unsigned NumResets = 1,
  parameter int unsigned ReleaseCycles = 12,
  parameter logic [NumResets-1:0] ActiveHighMask = '0
) (
  input  logic ref_clk_i,
  input  logic [5:1]           runtime_reset_triggers_i,
  output logic [NumResets-1:0] reset_o,
  output logic                 runtime_reset_requested_o,
  output logic                 runtime_reset_active_o,
  output logic                 runtime_reset_done_o
);
  int unsigned runtime_reset_at_cycle;
  int unsigned runtime_reset_hold_cycles;
  int unsigned runtime_reset_trigger;
  int unsigned runtime_reset_trigger_timeout_cycles;

  initial begin
    if (NumResets == 0 || ReleaseCycles == 0)
      $fatal(1, "invalid generated reset contract resets=%0d cycles=%0d", NumResets, ReleaseCycles);
    runtime_reset_at_cycle = 0;
    runtime_reset_hold_cycles = 0;
    runtime_reset_trigger = 0;
    runtime_reset_trigger_timeout_cycles = 100000;
    void'($value$plusargs("SOCGEN_RUNTIME_RESET_AT_CYCLE=%d", runtime_reset_at_cycle));
    void'($value$plusargs("SOCGEN_RUNTIME_RESET_HOLD_CYCLES=%d", runtime_reset_hold_cycles));
    void'($value$plusargs("SOCGEN_RUNTIME_RESET_TRIGGER=%d", runtime_reset_trigger));
    void'($value$plusargs("SOCGEN_RUNTIME_RESET_TRIGGER_TIMEOUT_CYCLES=%d",
                         runtime_reset_trigger_timeout_cycles));
    if ((runtime_reset_at_cycle == 0) != (runtime_reset_hold_cycles == 0))
      $fatal(1, "runtime reset requires both cycle and hold values cycle=%0d hold=%0d",
             runtime_reset_at_cycle, runtime_reset_hold_cycles);
    if (runtime_reset_trigger > 5)
      $fatal(1, "runtime reset trigger must be 0..5 trigger=%0d", runtime_reset_trigger);
    if (runtime_reset_trigger_timeout_cycles == 0)
      $fatal(1, "runtime reset trigger timeout must be positive");
    runtime_reset_requested_o = runtime_reset_at_cycle != 0;
    runtime_reset_active_o = 1'b0;
    runtime_reset_done_o = 1'b0;
    reset_o = ActiveHighMask;
    repeat (ReleaseCycles) @(posedge ref_clk_i);
    reset_o = ~ActiveHighMask;
    if (runtime_reset_requested_o) begin
      repeat (runtime_reset_at_cycle) @(posedge ref_clk_i);
      if (runtime_reset_trigger != 0) begin
        int unsigned trigger_wait_cycles;
        trigger_wait_cycles = 0;
        while (!runtime_reset_triggers_i[runtime_reset_trigger] &&
               trigger_wait_cycles < runtime_reset_trigger_timeout_cycles) begin
          @(posedge ref_clk_i);
          trigger_wait_cycles++;
        end
        if (!runtime_reset_triggers_i[runtime_reset_trigger])
          $fatal(1, "runtime reset trigger timeout trigger=%0d cycles=%0d",
                 runtime_reset_trigger, trigger_wait_cycles);
        $display("SOCGEN_RUNTIME_RESET_TRIGGER trigger=%0d wait_cycles=%0d",
                 runtime_reset_trigger, trigger_wait_cycles);
      end
      runtime_reset_active_o = 1'b1;
      reset_o = ActiveHighMask;
      $display("SOCGEN_RUNTIME_RESET_ASSERT cycle=%0d hold=%0d trigger=%0d",
               runtime_reset_at_cycle, runtime_reset_hold_cycles, runtime_reset_trigger);
      repeat (runtime_reset_hold_cycles) @(posedge ref_clk_i);
      reset_o = ~ActiveHighMask;
      runtime_reset_active_o = 1'b0;
      runtime_reset_done_o = 1'b1;
      $display("SOCGEN_RUNTIME_RESET_RELEASE cycle=%0d hold=%0d trigger=%0d",
               runtime_reset_at_cycle, runtime_reset_hold_cycles, runtime_reset_trigger);
    end
  end
endmodule
