`timescale 1ns/1ps

// Deterministic AHB-Lite producer for the scalar adapters and passive VIP.
module ocn_tb_scalar_ahb_burst_master (
  input logic clk_i,
  input logic rst_ni,
  output logic [31:0] haddr_o,
  output logic [1:0]  htrans_o,
  output logic        hwrite_o,
  output logic [2:0]  hsize_o,
  output logic [2:0]  hburst_o,
  output logic [3:0]  hprot_o,
  output logic [31:0] hwdata_o,
  input logic [31:0]  hrdata_i,
  input logic         hready_i,
  input logic         hresp_i,
  output logic        done_o,
  output logic        failed_o
);
  task automatic wait_for_ready;
    begin
      do @(posedge clk_i); while (hready_i !== 1'b1);
    end
  endtask

  task automatic issue_write_burst(
    input logic [31:0] start_address,
    input logic [2:0] burst,
    input int unsigned beats,
    input logic [31:0] seed,
    input logic wrap
  );
    int unsigned beat_index;
    logic [31:0] address;
    int unsigned wrap_bytes;
    begin
      wrap_bytes = beats * 4;
      wait_for_ready();
      @(negedge clk_i);
      haddr_o = start_address;
      htrans_o = 2'b10;
      hwrite_o = 1'b1;
      hsize_o = 3'd2;
      hburst_o = burst;
      hprot_o = 4'b0011;
      do @(posedge clk_i); while (hready_i !== 1'b1);
      for (beat_index = 1; beat_index < beats; beat_index++) begin
        address = start_address + beat_index * 4;
        if (wrap)
          address = (start_address & ~(wrap_bytes - 1)) | (address & (wrap_bytes - 1));
        @(negedge clk_i);
        haddr_o = address;
        htrans_o = 2'b11;
        hwrite_o = 1'b1;
        hsize_o = 3'd2;
        hburst_o = burst;
        hprot_o = 4'b0011;
        hwdata_o = seed + beat_index - 1;
        do @(posedge clk_i); while (hready_i !== 1'b1);
      end
      @(negedge clk_i);
      htrans_o = 2'b00;
      hburst_o = 3'b000;
      hwdata_o = seed + beats - 1;
      do @(posedge clk_i); while (hready_i !== 1'b1);
      if (hresp_i !== 1'b0)
        failed_o = 1'b1;
    end
  endtask

  initial begin
    haddr_o = '0;
    htrans_o = 2'b00;
    hwrite_o = 1'b0;
    hsize_o = 3'd2;
    hburst_o = 3'b000;
    hprot_o = 4'b0011;
    hwdata_o = '0;
    done_o = 1'b0;
    failed_o = 1'b0;
    wait (rst_ni === 1'b1);
    issue_write_burst(32'h0000_0080, 3'b011, 4, 32'hca00_0000, 1'b0);
    issue_write_burst(32'h0000_031c, 3'b100, 8, 32'hcb00_0000, 1'b1);
    @(negedge clk_i);
    htrans_o = 2'b00;
    done_o = 1'b1;
  end
endmodule
