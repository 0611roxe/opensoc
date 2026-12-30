`timescale 1ns/1ps

`ifndef OCN_CDC_SRC_HALF_NS
`define OCN_CDC_SRC_HALF_NS 4
`endif

`ifndef OCN_CDC_FABRIC_HALF_NS
`define OCN_CDC_FABRIC_HALF_NS 7
`endif

`ifndef OCN_CDC_PHASE_NS
`define OCN_CDC_PHASE_NS 0
`endif

`ifndef OCN_CDC_STRESS_ITERS
`define OCN_CDC_STRESS_ITERS 0
`endif

module ocn_tb_rw_responder (
  input logic clk_i,
  input logic rst_ni,
  input logic stall_reads_i,
  output int unsigned ar_accept_count_o,
  AXI_BUS.Slave axi
);
  logic have_aw_q;
  logic have_w_q;
  logic read_pending_q;
  logic [axi.AXI_ID_WIDTH-1:0] aw_id_q;
  logic [axi.AXI_ID_WIDTH-1:0] ar_id_q;
  logic [axi.AXI_ADDR_WIDTH-1:0] ar_addr_q;

  // Deliberately conservative one-read responder: it accepts a new AR only
  // after the preceding R has been retired.  This avoids a model-side
  // same-cycle replacement race while the CDC test intentionally backpressures
  // the R channel.
  assign axi.ar_ready = !stall_reads_i && !read_pending_q && !axi.r_valid;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      have_aw_q <= 1'b0;
      have_w_q <= 1'b0;
      read_pending_q <= 1'b0;
      aw_id_q <= '0;
      ar_id_q <= '0;
      ar_addr_q <= '0;
      ar_accept_count_o <= 0;
      axi.aw_ready <= 1'b1;
      axi.w_ready <= 1'b1;
      axi.b_valid <= 1'b0;
      axi.b_id <= '0;
      axi.b_resp <= axi_pkg::RESP_OKAY;
      axi.b_user <= '0;
      axi.r_valid <= 1'b0;
      axi.r_id <= '0;
      axi.r_data <= '0;
      axi.r_resp <= axi_pkg::RESP_OKAY;
      axi.r_last <= 1'b1;
      axi.r_user <= '0;
    end else begin
      axi.aw_ready <= !have_aw_q;
      axi.w_ready <= !have_w_q;
      if (axi.aw_valid && axi.aw_ready) begin
        have_aw_q <= 1'b1;
        aw_id_q <= axi.aw_id;
      end
      if (axi.w_valid && axi.w_ready) begin
        have_w_q <= 1'b1;
      end
      if (!axi.b_valid && have_aw_q && have_w_q) begin
        axi.b_valid <= 1'b1;
        axi.b_id <= aw_id_q;
        axi.b_resp <= axi_pkg::RESP_OKAY;
        axi.b_user <= '0;
        have_aw_q <= 1'b0;
        have_w_q <= 1'b0;
      end else if (axi.b_valid && axi.b_ready) begin
        axi.b_valid <= 1'b0;
      end
      if (axi.r_valid && axi.r_ready) begin
        axi.r_valid <= 1'b0;
      end
      if (read_pending_q && !axi.r_valid) begin
        axi.r_valid <= 1'b1;
        axi.r_id <= ar_id_q;
        axi.r_data <= 32'hc000_0000 | ar_addr_q;
        axi.r_resp <= axi_pkg::RESP_OKAY;
        axi.r_last <= 1'b1;
        axi.r_user <= '0;
        read_pending_q <= 1'b0;
      end
      if (axi.ar_valid && axi.ar_ready) begin
        read_pending_q <= 1'b1;
        ar_id_q <= axi.ar_id;
        ar_addr_q <= axi.ar_addr;
        ar_accept_count_o <= ar_accept_count_o + 1;
      end
    end
  end
endmodule

module tb_ocn_axi_ingress_cdc;
  localparam int unsigned AddrWidth = 32;
  localparam int unsigned DataWidth = 32;
  localparam int unsigned IdWidth = 4;
  localparam int unsigned UserWidth = 1;

  logic src_clk;
  logic fabric_clk;
  logic fabric_clock_enable = 1'b1;
  logic src_rst_n;
  logic fabric_rst_n;
  logic stall_reads;
  int unsigned ar_accept_count;
  int unsigned ar_accept_count_before;
  logic boundary_r_check;
  int unsigned boundary_r_seen;
  logic boundary_ar_check;
  int unsigned boundary_ar_seen;
  int unsigned cdc_stress_iters;
  logic [31:0] cdc_stress_lfsr;
  logic counter_clear;
  logic [31:0] command_fifo_hwm;
  logic [31:0] source_wait_cycles;
  logic [31:0] destination_command_wait_cycles;
  logic [31:0] destination_response_wait_cycles;
  logic destination_clock_active;
  logic destination_clear_pending;
  logic telemetry_overflow;

  AXI_BUS #(
    .AXI_ADDR_WIDTH(AddrWidth), .AXI_DATA_WIDTH(DataWidth),
    .AXI_ID_WIDTH(IdWidth), .AXI_USER_WIDTH(UserWidth)
  ) source_axi ();
  AXI_BUS #(
    .AXI_ADDR_WIDTH(AddrWidth), .AXI_DATA_WIDTH(DataWidth),
    .AXI_ID_WIDTH(IdWidth), .AXI_USER_WIDTH(UserWidth)
  ) fabric_axi ();

  ocn_axi_ingress_cdc #(
    .IdWidth(IdWidth), .AddrWidth(AddrWidth), .DataWidth(DataWidth),
    .UserWidth(UserWidth), .LogDepth(2)
  ) dut (
    .src_clk_i(src_clk), .src_rst_ni(src_rst_n), .counter_clear_i(counter_clear),
    .src_axi(source_axi), .fabric_clk_i(fabric_clk), .fabric_rst_ni(fabric_rst_n),
    .fabric_axi(fabric_axi), .command_fifo_hwm_o(command_fifo_hwm),
    .source_wait_cycles_o(source_wait_cycles),
    .destination_command_wait_cycles_o(destination_command_wait_cycles),
    .destination_response_wait_cycles_o(destination_response_wait_cycles),
    .destination_clock_active_o(destination_clock_active),
    .destination_clear_pending_o(destination_clear_pending),
    .overflow_sticky_o(telemetry_overflow)
  );
  ocn_tb_rw_responder responder (
    .clk_i(fabric_clk), .rst_ni(fabric_rst_n), .stall_reads_i(stall_reads),
    .ar_accept_count_o(ar_accept_count), .axi(fabric_axi)
  );

  always #`OCN_CDC_SRC_HALF_NS src_clk = ~src_clk;
  initial begin
    fabric_clk = 1'b0;
    #(`OCN_CDC_PHASE_NS);
    forever begin
      #`OCN_CDC_FABRIC_HALF_NS;
      if (fabric_clock_enable)
        fabric_clk = ~fabric_clk;
      else
        fabric_clk = 1'b0;
    end
  end

  always_ff @(posedge src_clk or negedge src_rst_n) begin
    if (!src_rst_n) begin
      boundary_r_seen <= 0;
    end else if (boundary_r_check && source_axi.r_valid && source_axi.r_ready) begin
      if (source_axi.r_id !== boundary_r_seen[IdWidth-1:0] ||
          source_axi.r_data !== (32'hc000_0200 + (boundary_r_seen * 4)) ||
          source_axi.r_resp !== axi_pkg::RESP_OKAY || !source_axi.r_last) begin
        $fatal(1, "CDC response order/payload mismatch n=%0d id=%h data=%h resp=%b",
               boundary_r_seen, source_axi.r_id, source_axi.r_data, source_axi.r_resp);
      end
      boundary_r_seen <= boundary_r_seen + 1;
    end
  end

  always_ff @(posedge fabric_clk or negedge fabric_rst_n) begin
    if (!fabric_rst_n) begin
      boundary_ar_seen <= 0;
    end else if (boundary_ar_check && fabric_axi.ar_valid && fabric_axi.ar_ready) begin
      if (fabric_axi.ar_id !== boundary_ar_seen[IdWidth-1:0] ||
          fabric_axi.ar_addr !== (32'h0000_0200 + (boundary_ar_seen * 4))) begin
        $fatal(1, "CDC request order/payload mismatch n=%0d id=%h addr=%h",
               boundary_ar_seen, fabric_axi.ar_id, fabric_axi.ar_addr);
      end
      boundary_ar_seen <= boundary_ar_seen + 1;
    end
  end

  task automatic write_word(input logic [31:0] address, input logic [31:0] data,
                            input logic [IdWidth-1:0] id);
    begin
      @(negedge src_clk);
      source_axi.aw_id <= id;
      source_axi.aw_addr <= address;
      source_axi.aw_len <= '0;
      source_axi.aw_size <= 3'd2;
      source_axi.aw_burst <= axi_pkg::BURST_INCR;
      source_axi.aw_lock <= 1'b0;
      source_axi.aw_cache <= '0;
      source_axi.aw_prot <= '0;
      source_axi.aw_qos <= '0;
      source_axi.aw_region <= '0;
      source_axi.aw_user <= '0;
      source_axi.aw_valid <= 1'b1;
      do @(posedge src_clk); while (!source_axi.aw_ready);
      @(negedge src_clk);
      source_axi.aw_valid <= 1'b0;
      source_axi.w_data <= data;
      source_axi.w_strb <= '1;
      source_axi.w_last <= 1'b1;
      source_axi.w_user <= '0;
      source_axi.w_valid <= 1'b1;
      do @(posedge src_clk); while (!source_axi.w_ready);
      @(negedge src_clk);
      source_axi.w_valid <= 1'b0;
      do @(posedge src_clk); while (!source_axi.b_valid);
      if (source_axi.b_id !== id || source_axi.b_resp !== axi_pkg::RESP_OKAY) begin
        $fatal(1, "write response mismatch id=%h resp=%b", source_axi.b_id, source_axi.b_resp);
      end
    end
  endtask

  task automatic read_word(input logic [31:0] address, input logic [IdWidth-1:0] id);
    begin
      @(negedge src_clk);
      source_axi.ar_id <= id;
      source_axi.ar_addr <= address;
      source_axi.ar_len <= '0;
      source_axi.ar_size <= 3'd2;
      source_axi.ar_burst <= axi_pkg::BURST_INCR;
      source_axi.ar_lock <= 1'b0;
      source_axi.ar_cache <= '0;
      source_axi.ar_prot <= '0;
      source_axi.ar_qos <= '0;
      source_axi.ar_region <= '0;
      source_axi.ar_user <= '0;
      source_axi.ar_valid <= 1'b1;
      do @(posedge src_clk); while (!source_axi.ar_ready);
      @(negedge src_clk);
      source_axi.ar_valid <= 1'b0;
      do @(posedge src_clk); while (!source_axi.r_valid);
      if (source_axi.r_id !== id || source_axi.r_data !== (32'hc000_0000 | address) ||
          source_axi.r_resp !== axi_pkg::RESP_OKAY || !source_axi.r_last) begin
        $fatal(1, "read response mismatch id=%h data=%h resp=%b", source_axi.r_id,
               source_axi.r_data, source_axi.r_resp);
      end
    end
  endtask

  task automatic start_read(input logic [31:0] address, input logic [IdWidth-1:0] id);
    begin
      @(negedge src_clk);
      source_axi.ar_id <= id;
      source_axi.ar_addr <= address;
      source_axi.ar_len <= '0;
      source_axi.ar_size <= 3'd2;
      source_axi.ar_burst <= axi_pkg::BURST_INCR;
      source_axi.ar_lock <= 1'b0;
      source_axi.ar_cache <= '0;
      source_axi.ar_prot <= '0;
      source_axi.ar_qos <= '0;
      source_axi.ar_region <= '0;
      source_axi.ar_user <= '0;
      source_axi.ar_valid <= 1'b1;
    end
  endtask

  task automatic wait_read_accept();
    begin
      do @(posedge src_clk); while (!source_axi.ar_ready);
    end
  endtask

  task automatic check_no_spurious_response(input int unsigned cycles);
    begin
      repeat (cycles) begin
        @(posedge src_clk);
        if (source_axi.b_valid || source_axi.r_valid)
          $fatal(1, "spurious response around POR release");
      end
    end
  endtask

  initial begin
    source_axi.aw_valid = 1'b0;
    source_axi.w_valid = 1'b0;
    source_axi.b_ready = 1'b1;
    source_axi.ar_valid = 1'b0;
    source_axi.r_ready = 1'b1;
    cdc_stress_iters = `OCN_CDC_STRESS_ITERS;
    void'($value$plusargs("OCN_CDC_STRESS_ITERS=%d", cdc_stress_iters));
    cdc_stress_lfsr = 32'hc0dc_5eed;
    src_clk = 1'b0;
    src_rst_n = 1'b0;
    fabric_rst_n = 1'b0;
    stall_reads = 1'b0;
    boundary_r_check = 1'b0;
    boundary_ar_check = 1'b0;
    counter_clear = 1'b0;
    repeat (4) @(posedge src_clk);
    src_rst_n = 1'b1;
    repeat (3) @(posedge fabric_clk);
    fabric_rst_n = 1'b1;
    repeat (80) @(posedge src_clk);
    if (!destination_clock_active || destination_clear_pending)
      $fatal(1, "CDC destination liveness did not converge active=%0b pending=%0b",
             destination_clock_active, destination_clear_pending);
    write_word(32'h0000_0040, 32'h1234_5678, 4'h3);
    read_word(32'h0000_0080, 4'h7);
    // Let the previous AR read-credit synchronize back before measuring the
    // exact four-entry full boundary below.
    repeat (6) @(posedge src_clk);

    // Fill the four-entry AR FIFO while the fabric accepts no reads.  Holding
    // RREADY low during drain also fills the reverse R FIFO, exercising both
    // full boundaries before the synchronized pointers return credit.
    $display("CDC_BOUNDARY_FULL_EMPTY");
    stall_reads = 1'b1;
    source_axi.r_ready = 1'b0;
    // Wait for the fabric-domain throttle to take effect before filling the
    // source FIFO.
    repeat (2) @(posedge fabric_clk);
    if (fabric_axi.ar_ready)
      $fatal(1, "fabric read throttle did not assert");
    ar_accept_count_before = ar_accept_count;
    boundary_ar_check = 1'b1;
    // The destination half adds a two-entry spill register in front of the
    // consumer. Thus four Gray-FIFO entries plus two prefetch entries are
    // accepted before the seventh AR must see source backpressure.
    for (int unsigned i = 0; i < 6; i++) begin
      start_read(32'h0000_0200 + (i * 4), i[IdWidth-1:0]);
      wait_read_accept();
    end
    start_read(32'h0000_0218, 4'h6);
    repeat (8) begin
      @(posedge src_clk);
      if (source_axi.ar_ready)
        $fatal(1, "AR FIFO accepted a seventh request while destination was stalled");
    end
    // Start watching immediately: once the fabric is released, the held AR
    // may regain credit before the R FIFO reaches its full boundary.  AXI
    // requires VALID to drop after that first handshake, not later.
    fork
      begin
        do @(posedge src_clk); while (!source_axi.ar_ready);
        @(negedge src_clk);
        source_axi.ar_valid <= 1'b0;
      end
    join_none
    stall_reads = 1'b0;
    // Hold source RREADY low until the reverse FIFO is full.  The responder
    // then correctly backpressures further ARs; release RREADY before waiting
    // for the pending seventh AR's returned credit, avoiding an intentional
    // channel-level circular stall in this stress setup.
    do @(posedge fabric_clk); while (!(fabric_axi.r_valid && !fabric_axi.r_ready));
    $display("CDC_BOUNDARY_R_FIFO_FULL");
    @(negedge src_clk);
    boundary_r_check = 1'b1;
    source_axi.r_ready = 1'b1;
    do @(posedge src_clk); while (boundary_r_seen != 7);
    wait fork;
    boundary_r_check = 1'b0;
    boundary_ar_check = 1'b0;
    // Allow the two-stage pointer synchronizers and two-entry spill buffers
    // on both directions to observe the final drain before checking empty.
    repeat (12) @(posedge fabric_clk);
    repeat (8) @(posedge src_clk);
    if (fabric_axi.ar_valid || fabric_axi.r_valid || !source_axi.ar_ready)
      $fatal(1, "CDC FIFO did not return to empty/not-full state");
    if (ar_accept_count != (ar_accept_count_before + 7))
      $fatal(1, "CDC read acceptance count mismatch got=%0d expected=%0d", ar_accept_count,
             ar_accept_count_before + 7);
    read_word(32'h0000_0220, 4'h5);
    if (ar_accept_count != (ar_accept_count_before + 8))
      $fatal(1, "CDC did not accept the first request after empty");
    if (command_fifo_hwm < 4 || command_fifo_hwm > 8)
      $fatal(1, "CDC telemetry FIFO HWM out of range value=%0d", command_fifo_hwm);
    if (source_wait_cycles == 0)
      $fatal(1, "CDC telemetry did not record source backpressure");
    if (destination_command_wait_cycles == 0)
      $fatal(1, "CDC telemetry did not record destination command backpressure");
    if (destination_response_wait_cycles == 0)
      $fatal(1, "CDC telemetry did not record destination response backpressure");
    if (telemetry_overflow)
      $fatal(1, "CDC telemetry overflowed during directed boundary test");
    $display("CDC_TELEMETRY_PASS hwm=%0d source_wait=%0d destination_command_wait=%0d destination_response_wait=%0d",
             command_fifo_hwm, source_wait_cycles, destination_command_wait_cycles,
             destination_response_wait_cycles);
    @(negedge src_clk);
    counter_clear = 1'b1;
    @(negedge src_clk);
    counter_clear = 1'b0;
    repeat (4) @(posedge fabric_clk);
    repeat (4) @(posedge src_clk);
    if (command_fifo_hwm != 0 || source_wait_cycles != 0 ||
        destination_command_wait_cycles != 0 || destination_response_wait_cycles != 0 ||
        telemetry_overflow)
      $fatal(1, "CDC telemetry clear failed hwm=%0d source=%0d destination_command=%0d destination_response=%0d overflow=%0b",
             command_fifo_hwm, source_wait_cycles, destination_command_wait_cycles,
             destination_response_wait_cycles, telemetry_overflow);
    $display("CDC_TELEMETRY_CLEAR_PASS");

    // Recreate both FIFO pressure boundaries, then interrupt the transaction
    // set with a runtime reset.  This is intentionally separate from POR:
    // all queues contain live traffic when reset asserts, so post-reset AXI
    // must not expose an old R response or retain a stale source credit.
    $display("CDC_BOUNDARY_RUNTIME_RESET_NEAR_FULL");
    stall_reads = 1'b1;
    source_axi.r_ready = 1'b0;
    repeat (2) @(posedge fabric_clk);
    if (fabric_axi.ar_ready)
      $fatal(1, "runtime-reset read throttle did not assert");
    for (int unsigned i = 0; i < 6; i++) begin
      start_read(32'h0000_0300 + (i * 4), i[IdWidth-1:0]);
      wait_read_accept();
    end
    start_read(32'h0000_0318, 4'h6);
    repeat (8) begin
      @(posedge src_clk);
      if (source_axi.ar_ready)
        $fatal(1, "runtime-reset AR FIFO accepted a seventh request while stalled");
    end
    fork
      begin
        do @(posedge src_clk); while (!source_axi.ar_ready);
        @(negedge src_clk);
        source_axi.ar_valid <= 1'b0;
      end
    join_none
    stall_reads = 1'b0;
    do @(posedge fabric_clk); while (!(fabric_axi.r_valid && !fabric_axi.r_ready));
    @(negedge src_clk);
    src_rst_n = 1'b0;
    fabric_rst_n = 1'b0;
    source_axi.ar_valid <= 1'b0;
    repeat (3) @(posedge fabric_clk);
    fabric_rst_n = 1'b1;
    repeat (3) @(posedge src_clk);
    src_rst_n = 1'b1;
    wait fork;
    stall_reads = 1'b0;
    @(negedge src_clk);
    source_axi.r_ready = 1'b1;
    check_no_spurious_response(8);
    repeat (8) @(posedge fabric_clk);
    if (fabric_axi.ar_valid || fabric_axi.r_valid || !source_axi.ar_ready)
      $fatal(1, "runtime-reset CDC FIFO did not converge empty/not-full");
    read_word(32'h0000_0340, 4'hb);
    $display("CDC_BOUNDARY_RUNTIME_RESET_NEAR_FULL_PASS");

    // Gray FIFOs require simultaneous asynchronous POR assertion. Release
    // each domain on a local clock, first source then fabric, with no traffic
    // outstanding. No response may be fabricated during pointer convergence.
    $display("CDC_BOUNDARY_POR_SRC_FIRST");
    @(negedge src_clk);
    src_rst_n = 1'b0;
    fabric_rst_n = 1'b0;
    repeat (3) @(posedge src_clk);
    src_rst_n = 1'b1;
    repeat (2) @(posedge fabric_clk);
    fabric_rst_n = 1'b1;
    check_no_spurious_response(4);
    write_word(32'h0000_00c0, 32'h89ab_cdef, 4'h5);
    read_word(32'h0000_0100, 4'h9);

    // The inverse release order is also a legal POR sequence. The source is
    // kept idle until both local reset releases have completed.
    $display("CDC_BOUNDARY_POR_FABRIC_FIRST");
    @(negedge src_clk);
    src_rst_n = 1'b0;
    fabric_rst_n = 1'b0;
    repeat (3) @(posedge fabric_clk);
    fabric_rst_n = 1'b1;
    repeat (3) @(posedge src_clk);
    src_rst_n = 1'b1;
    check_no_spurious_response(4);
    write_word(32'h0000_0140, 32'hfeed_face, 4'h6);
    read_word(32'h0000_0180, 4'ha);

    // Long deterministic pressure repeats the two FIFO boundary conditions
    // without changing the responder into an unrealistic multi-read model.
    // The cumulative address/ID sequence deliberately matches the existing
    // boundary checker, so every accepted AR and every returned R beat is
    // checked for ordering and payload, not merely counted.
    if (cdc_stress_iters != 0) begin
      int unsigned expected_r_total;
      int unsigned expected_ar_total;
      int unsigned base_index;
      int unsigned drain_cycles;
      logic [IdWidth-1:0] stress_id;
      $display("CDC_LONG_STRESS_START iters=%0d", cdc_stress_iters);
      // read_word() validates the payload when RVALID rises; allow the
      // source-domain response register to retire before re-enabling the
      // cumulative long-stress checker.
      repeat (4) @(posedge src_clk);
      if (source_axi.r_valid)
        $fatal(1, "long CDC stress started with a stale R response");
      boundary_r_check = 1'b1;
      boundary_ar_check = 1'b1;
      for (int unsigned batch = 0; batch < cdc_stress_iters; batch++) begin
        // Runtime/POR resets clear the directed-boundary counters.  Continue
        // from their actual value instead of assuming the first boundary ran
        // in this same reset epoch.
        base_index = boundary_r_seen;
        expected_r_total = base_index + 7;
        expected_ar_total = base_index + 7;
        stall_reads = 1'b1;
        @(negedge src_clk);
        source_axi.r_ready <= 1'b0;
        repeat (2) @(posedge fabric_clk);
        if (fabric_axi.ar_ready)
          $fatal(1, "long CDC stress read throttle did not assert batch=%0d", batch);
        for (int unsigned i = 0; i < 6; i++) begin
          stress_id = base_index + i;
          start_read(32'h0000_0200 + ((base_index + i) * 4), stress_id);
          wait_read_accept();
        end
        stress_id = base_index + 6;
        start_read(32'h0000_0200 + ((base_index + 6) * 4), stress_id);
        repeat (8) begin
          @(posedge src_clk);
          if (source_axi.ar_ready)
            $fatal(1, "long CDC stress accepted seventh AR batch=%0d", batch);
        end
        fork
          begin
            do @(posedge src_clk); while (!source_axi.ar_ready);
            @(negedge src_clk);
            source_axi.ar_valid <= 1'b0;
          end
        join_none
        stall_reads = 1'b0;
        do @(posedge fabric_clk); while (!(fabric_axi.r_valid && !fabric_axi.r_ready));
        drain_cycles = 0;
        while (boundary_r_seen < expected_r_total && drain_cycles < 2000) begin
          @(negedge src_clk);
          cdc_stress_lfsr = {cdc_stress_lfsr[30:0],
                             cdc_stress_lfsr[31] ^ cdc_stress_lfsr[21] ^
                             cdc_stress_lfsr[1] ^ cdc_stress_lfsr[0]};
          // Force the final beat through; all earlier beats see reproducible
          // random RREADY pressure and are still sampled on a negedge drive.
          source_axi.r_ready <= cdc_stress_lfsr[0] |
                                (boundary_r_seen >= (expected_r_total - 1));
          @(posedge src_clk);
          drain_cycles++;
        end
        @(negedge src_clk);
        source_axi.r_ready <= 1'b1;
        do @(posedge src_clk); while (boundary_r_seen < expected_r_total);
        wait fork;
        if (boundary_ar_seen != expected_ar_total || boundary_r_seen != expected_r_total)
          $fatal(1, "long CDC stress count mismatch batch=%0d ar=%0d/%0d r=%0d/%0d",
                 batch, boundary_ar_seen, expected_ar_total, boundary_r_seen, expected_r_total);
      end
      boundary_r_check = 1'b0;
      boundary_ar_check = 1'b0;
      $display("CDC_LONG_STRESS_PASS iters=%0d requests=%0d responses=%0d",
               cdc_stress_iters, boundary_ar_seen, boundary_r_seen);
    end
    // A stopped destination cannot consume a clear request. Software must see
    // both the inactive clock and the pending clear, then observe completion
    // after the clock resumes.
    @(negedge fabric_clk);
    fabric_clock_enable = 1'b0;
    repeat (80) @(posedge src_clk);
    if (destination_clock_active)
      $fatal(1, "CDC destination clock-active status did not time out");
    @(negedge src_clk);
    counter_clear = 1'b1;
    @(negedge src_clk);
    counter_clear = 1'b0;
    repeat (8) @(posedge src_clk);
    if (!destination_clear_pending)
      $fatal(1, "CDC clear did not remain pending while destination clock stopped");
    $display("CDC_TELEMETRY_STOPPED_CLEAR_PENDING_PASS");
    fabric_clock_enable = 1'b1;
    repeat (80) @(posedge src_clk);
    if (!destination_clock_active || destination_clear_pending ||
        destination_command_wait_cycles != 0 || destination_response_wait_cycles != 0)
      $fatal(1, "CDC clear did not complete after destination clock resumed active=%0b pending=%0b command=%0d response=%0d",
             destination_clock_active, destination_clear_pending,
             destination_command_wait_cycles, destination_response_wait_cycles);
    $display("CDC_TELEMETRY_CLOCK_RESUME_CLEAR_ACK_PASS");
    // White-box saturation setup avoids billions of simulation cycles while
    // preserving the real overflow decision and clear paths.
    force dut.i_axi_cdc.i_axi_cdc.source_wait_cycles_o = 32'hffff_ffff;
    force dut.i_axi_cdc.i_axi_cdc.command_wait = 1'b1;
    @(posedge src_clk);
    #1;
    release dut.i_axi_cdc.i_axi_cdc.command_wait;
    release dut.i_axi_cdc.i_axi_cdc.source_wait_cycles_o;
    if (!telemetry_overflow)
      $fatal(1, "CDC source telemetry saturation did not set overflow");
    @(negedge src_clk); counter_clear = 1'b1;
    @(negedge src_clk); counter_clear = 1'b0;
    repeat (12) @(posedge src_clk);
    if (telemetry_overflow || destination_clear_pending)
      $fatal(1, "CDC source overflow clear failed overflow=%0b pending=%0b",
             telemetry_overflow, destination_clear_pending);
    $display("CDC_TELEMETRY_SOURCE_OVERFLOW_PASS");

    force dut.i_axi_cdc.i_axi_cdc.destination_command_wait_q = 32'hffff_ffff;
    force dut.i_axi_cdc.i_axi_cdc.destination_command_wait = 1'b1;
    @(posedge fabric_clk);
    #1;
    release dut.i_axi_cdc.i_axi_cdc.destination_command_wait;
    release dut.i_axi_cdc.i_axi_cdc.destination_command_wait_q;
    repeat (8) @(posedge src_clk);
    if (!telemetry_overflow)
      $fatal(1, "CDC destination telemetry saturation did not set overflow");
    @(negedge src_clk); counter_clear = 1'b1;
    @(negedge src_clk); counter_clear = 1'b0;
    repeat (16) @(posedge src_clk);
    if (telemetry_overflow || destination_clear_pending)
      $fatal(1, "CDC destination overflow clear failed overflow=%0b pending=%0b",
             telemetry_overflow, destination_clear_pending);
    $display("CDC_TELEMETRY_DESTINATION_OVERFLOW_PASS");
    $display("TB_OCN_AXI_INGRESS_CDC_PASS");
    $finish;
  end

  initial begin
    #1000000000;
    $fatal(1, "AXI ingress CDC testbench timeout");
  end
endmodule
