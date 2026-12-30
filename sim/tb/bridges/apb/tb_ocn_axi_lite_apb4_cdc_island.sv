`timescale 1ns/1ps

`ifndef OCN_APB_CDC_SEED
`define OCN_APB_CDC_SEED 32'h0cda_2026
`endif
`ifndef OCN_APB_CDC_ITERS
`define OCN_APB_CDC_ITERS 64
`endif
`ifndef OCN_APB_FABRIC_HALF_NS
`define OCN_APB_FABRIC_HALF_NS 5
`endif
`ifndef OCN_APB_PERIPH_HALF_NS
`define OCN_APB_PERIPH_HALF_NS 7
`endif

module ocn_tb_apb4_cdc_slave (
  input logic clk_i,
  APB.Slave apb,
  output logic [7:0] prot_seen_o,
  output logic [15:0] strb_seen_o,
  output logic [15:0] wait_seen_o,
  output int unsigned transfer_count_o
);
  logic wait_q;
  logic [31:0] prng_q;
  logic [31:0] next_prng_q;
  logic [3:0] wait_left_q;
  logic access_active_q;
  function automatic logic [31:0] next_prng(input logic [31:0] state);
    next_prng = state * 32'h0019_660d + 32'h3c6e_f35f;
  endfunction
  assign next_prng_q = next_prng(prng_q);
  always @(posedge clk_i) begin
    if (!apb.psel || !apb.penable) begin
      access_active_q <= 1'b0;
      wait_q <= 1'b0;
    end else if (!access_active_q) begin
      prng_q <= next_prng_q;
      wait_left_q <= next_prng_q[3:0];
      wait_seen_o[next_prng_q[3:0]] <= 1'b1;
      access_active_q <= 1'b1;
    end else if (wait_left_q != 0) begin
      wait_left_q <= wait_left_q - 1'b1;
    end else if (wait_q) begin
        wait_q <= 1'b0;
        transfer_count_o <= transfer_count_o + 1;
        prot_seen_o[apb.pprot] <= 1'b1;
        if (apb.pwrite) strb_seen_o[apb.pstrb] <= 1'b1;
        access_active_q <= 1'b0;
    end else begin
      wait_q <= 1'b1;
    end
  end
  initial begin
    wait_q = 1'b0;
    prng_q = `OCN_APB_CDC_SEED;
    wait_left_q = '0;
    access_active_q = 1'b0;
    prot_seen_o = '0;
    strb_seen_o = '0;
    wait_seen_o = '0;
    transfer_count_o = 0;
  end
  assign apb.pready = wait_q;
  assign apb.prdata = 32'hac00_0000 | apb.paddr;
  assign apb.pslverr = apb.paddr[12];
endmodule

module tb_ocn_axi_lite_apb4_cdc_island;
  localparam int unsigned WatchdogDelay =
      (`OCN_APB_CDC_ITERS * 1000 > 200000) ? (`OCN_APB_CDC_ITERS * 1000) : 200000;
  typedef axi_pkg::xbar_rule_32_t rule_t;
  localparam rule_t [0:0] AddrMap = '{'{idx: 0, start_addr: 32'h0000_0000, end_addr: 32'h0000_2000}};
  logic fabric_clk;
  logic periph_clk;
  logic fabric_rst_n;
  logic periph_rst_n;
  logic [7:0] prot_seen;
  logic [15:0] strb_seen;
  logic [15:0] wait_seen;
  int unsigned transfer_count;
  AXI_LITE #(.AXI_ADDR_WIDTH(32), .AXI_DATA_WIDTH(32)) axi_lite ();
  APB #(.ADDR_WIDTH(32), .DATA_WIDTH(32)) apb ();
  ocn_axi_lite_apb4_cdc_island #(.rule_t(rule_t)) dut (
    .fabric_clk_i(fabric_clk), .fabric_rst_ni(fabric_rst_n), .axi_lite(axi_lite),
    .periph_clk_i(periph_clk), .periph_rst_ni(periph_rst_n), .apb_target(apb),
    .addr_map_i(AddrMap)
  );
  ocn_tb_apb4_cdc_slave slave (
    .clk_i(periph_clk), .apb(apb), .prot_seen_o(prot_seen),
    .strb_seen_o(strb_seen), .wait_seen_o(wait_seen), .transfer_count_o(transfer_count)
  );
  always #`OCN_APB_FABRIC_HALF_NS fabric_clk = ~fabric_clk;
  always #`OCN_APB_PERIPH_HALF_NS periph_clk = ~periph_clk;

  task automatic write_word(
    input logic [31:0] address,
    input logic [31:0] data,
    input logic [3:0] strb,
    input logic [2:0] prot,
    input axi_pkg::resp_t expected_resp
  );
    begin
      @(negedge fabric_clk);
      axi_lite.aw_addr <= address;
      axi_lite.aw_prot <= prot;
      axi_lite.aw_valid <= 1'b1;
      axi_lite.w_data <= data;
      axi_lite.w_strb <= strb;
      axi_lite.w_valid <= 1'b1;
      do @(posedge fabric_clk); while (!(axi_lite.aw_ready && axi_lite.w_ready));
      @(negedge fabric_clk);
      axi_lite.aw_valid <= 1'b0;
      axi_lite.w_valid <= 1'b0;
      do @(posedge fabric_clk); while (!axi_lite.b_valid);
      if (axi_lite.b_resp !== expected_resp) $fatal(1, "CDC APB write response mismatch");
      @(posedge fabric_clk);
    end
  endtask

  task automatic read_word(
    input logic [31:0] address,
    input logic [2:0] prot,
    input axi_pkg::resp_t expected_resp
  );
    begin
      @(negedge fabric_clk);
      axi_lite.ar_addr <= address;
      axi_lite.ar_prot <= prot;
      axi_lite.ar_valid <= 1'b1;
      do @(posedge fabric_clk); while (!axi_lite.ar_ready);
      @(negedge fabric_clk);
      axi_lite.ar_valid <= 1'b0;
      do @(posedge fabric_clk); while (!axi_lite.r_valid);
      if (axi_lite.r_data !== (32'hac00_0000 | address) || axi_lite.r_resp !== expected_resp)
        $fatal(1, "CDC APB read response mismatch");
      @(posedge fabric_clk);
    end
  endtask

  task automatic write_word_backpressured(
    input logic [31:0] address,
    input logic [31:0] data,
    input logic [3:0] strb,
    input logic [2:0] prot,
    input axi_pkg::resp_t expected_resp,
    input int unsigned stall_cycles
  );
    logic [1:0] held_resp;
    begin
      @(negedge fabric_clk);
      axi_lite.b_ready <= 1'b0;
      axi_lite.aw_addr <= address; axi_lite.aw_prot <= prot; axi_lite.aw_valid <= 1'b1;
      axi_lite.w_data <= data; axi_lite.w_strb <= strb; axi_lite.w_valid <= 1'b1;
      do @(posedge fabric_clk); while (!(axi_lite.aw_ready && axi_lite.w_ready));
      @(negedge fabric_clk);
      axi_lite.aw_valid <= 1'b0; axi_lite.w_valid <= 1'b0;
      do @(posedge fabric_clk); while (!axi_lite.b_valid);
      held_resp = axi_lite.b_resp;
      if (held_resp !== expected_resp) $fatal(1, "CDC APB B response mismatch before backpressure");
      repeat (stall_cycles) begin
        @(posedge fabric_clk);
        if (!axi_lite.b_valid || axi_lite.b_resp !== held_resp)
          $fatal(1, "CDC APB B channel changed while BREADY was low");
      end
      @(negedge fabric_clk);
      axi_lite.b_ready <= 1'b1;
      @(posedge fabric_clk);
    end
  endtask

  task automatic read_word_backpressured(
    input logic [31:0] address,
    input logic [2:0] prot,
    input axi_pkg::resp_t expected_resp,
    input int unsigned stall_cycles
  );
    logic [31:0] held_data;
    logic [1:0] held_resp;
    begin
      @(negedge fabric_clk);
      axi_lite.r_ready <= 1'b0;
      axi_lite.ar_addr <= address; axi_lite.ar_prot <= prot; axi_lite.ar_valid <= 1'b1;
      do @(posedge fabric_clk); while (!axi_lite.ar_ready);
      @(negedge fabric_clk);
      axi_lite.ar_valid <= 1'b0;
      do @(posedge fabric_clk); while (!axi_lite.r_valid);
      held_data = axi_lite.r_data;
      held_resp = axi_lite.r_resp;
      if (held_data !== (32'hac00_0000 | address) || held_resp !== expected_resp)
        $fatal(1, "CDC APB R response mismatch before backpressure");
      repeat (stall_cycles) begin
        @(posedge fabric_clk);
        if (!axi_lite.r_valid || axi_lite.r_data !== held_data || axi_lite.r_resp !== held_resp)
          $fatal(1, "CDC APB R channel changed while RREADY was low");
      end
      @(negedge fabric_clk);
      axi_lite.r_ready <= 1'b1;
      @(posedge fabric_clk);
    end
  endtask

  initial begin
    logic [31:0] address;
    logic [2:0] prot;
    logic [3:0] strb;
    axi_pkg::resp_t expected_resp;
    axi_lite.aw_valid = 1'b0;
    axi_lite.w_valid = 1'b0;
    axi_lite.b_ready = 1'b1;
    axi_lite.ar_valid = 1'b0;
    axi_lite.r_ready = 1'b1;
    fabric_clk = 1'b0;
    periph_clk = 1'b0;
    // Simultaneous POR assertion, followed by local synchronous releases.
    fabric_rst_n = 1'b0;
    periph_rst_n = 1'b0;
    repeat (4) @(posedge fabric_clk);
    fabric_rst_n = 1'b1;
    repeat (3) @(posedge periph_clk);
    periph_rst_n = 1'b1;
    write_word(32'h0000_0000, 32'hffff_ffff, 4'b0000, 3'b000, axi_pkg::RESP_OKAY);
    repeat (4) @(posedge periph_clk);
    if (transfer_count != 0) $fatal(1, "zero-strobe write crossed APB CDC");

    // Every non-zero APB4 strobe value must arrive at the APB3-side adapter;
    // all-zero strobe above is intentionally absorbed locally.
    for (int unsigned strobe = 1; strobe < 16; strobe++) begin
      write_word(32'h0000_0040 + (strobe << 2), 32'hcafe_0000 | strobe,
                 strobe[3:0], strobe[2:0], axi_pkg::RESP_OKAY);
    end
    // AXI-Lite responses must remain stable through a long fabric-side stall,
    // including an APB target error response.
    write_word_backpressured(32'h0000_0080, 32'hface_0080, 4'hf, 3'b101,
                             axi_pkg::RESP_OKAY, 32);
    read_word_backpressured(32'h0000_1080, 3'b010, axi_pkg::RESP_SLVERR, 32);
    for (int unsigned transaction = 0; transaction < `OCN_APB_CDC_ITERS; transaction++) begin
      address = (transaction[0] ? 32'h0000_1000 : 32'h0000_0000) |
                (((transaction & 8'h7f) + 1) << 2);
      prot = transaction[2:0];
      strb = transaction[3:0] | 4'h1;
      expected_resp = transaction[0] ? axi_pkg::RESP_SLVERR : axi_pkg::RESP_OKAY;
      write_word(address, 32'hdead_0000 | transaction, strb, prot, expected_resp);
      read_word(address, prot, expected_resp);
    end
    if (transfer_count != (15 + 2 + (`OCN_APB_CDC_ITERS * 2)))
      $fatal(1, "CDC APB transfer count mismatch got=%0d expected=%0d", transfer_count,
             15 + 2 + (`OCN_APB_CDC_ITERS * 2));
    if (prot_seen != '1 || strb_seen != 16'hfffe || wait_seen != '1)
      $fatal(1, "CDC APB coverage incomplete prot=%h strb=%h wait=%h", prot_seen, strb_seen, wait_seen);
    $display("TB_OCN_AXI_LITE_APB4_CDC_ISLAND_PASS");
    $finish;
  end
  initial begin
    #(WatchdogDelay);
    $fatal(1, "AXI-Lite APB4 CDC island testbench timeout");
  end
endmodule
