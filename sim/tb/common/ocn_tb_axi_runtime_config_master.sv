module ocn_tb_axi_runtime_config_master #(
  parameter int unsigned AddrWidth = 32,
  parameter int unsigned DataWidth = 64,
  parameter int unsigned IdWidth = 5,
  parameter int unsigned NumRegions = 1,
  parameter int unsigned MasterIndex = 0,
  parameter bit TestBootInvariant = 1'b0,
  parameter bit ExternalBoundaryAfterEnable = 1'b0,
  parameter int unsigned BootRegionIndex = 0,
  parameter int unsigned ManagementSize = 8192,
  parameter logic [AddrWidth-1:0] ManagementBase = 32'h1000_0000,
  parameter logic [AddrWidth-1:0] DataAddress = 32'h0100_0000,
  parameter logic [DataWidth-1:0] DataValue = 64'h7275_6e74_696d_6501,
  parameter int unsigned Iterations = 1000,
  parameter int unsigned WatchdogCycles = 100000
) (
  input logic clk_i,
  input logic rst_ni,
  AXI_BUS.Master axi,
  output logic done_o,
  output logic error_o
);
  localparam int unsigned AclWords = (NumRegions + 31) / 32;
  localparam int unsigned CfgLanes = DataWidth / 32;

  function automatic logic [31:0] acl_word_mask(input int unsigned word);
    int unsigned remaining;
    begin
      remaining = NumRegions - word * 32;
      if (remaining >= 32) acl_word_mask = 32'hffff_ffff;
      else acl_word_mask = (32'h1 << remaining) - 1'b1;
    end
  endfunction

  task automatic fail(input string message);
    begin
      $error("AXI runtime configuration master: %s", message);
      error_o = 1'b1;
    end
  endtask

  task automatic write_beat(input logic [AddrWidth-1:0] address,
                            input logic [2:0] size,
                            input logic [DataWidth-1:0] data,
                            input logic [DataWidth/8-1:0] strobe,
                            input logic [1:0] expected_resp);
    bit aw_pending, w_pending;
    int unsigned cycles;
    begin
      @(negedge clk_i);
      axi.aw_id = IdWidth'(1); axi.aw_addr = address; axi.aw_len = '0; axi.aw_size = size;
      axi.aw_burst = axi_pkg::BURST_INCR; axi.aw_lock = 1'b0; axi.aw_cache = '0;
      axi.aw_prot = '0; axi.aw_qos = '0; axi.aw_region = '0; axi.aw_atop = '0;
      axi.aw_user = '0; axi.aw_valid = 1'b1;
      axi.w_data = data; axi.w_strb = strobe; axi.w_last = 1'b1; axi.w_user = '0;
      axi.w_valid = 1'b1; aw_pending = 1'b1; w_pending = 1'b1; cycles = 0;
      while (aw_pending || w_pending) begin
        @(posedge clk_i);
        if (aw_pending && axi.aw_ready) aw_pending = 1'b0;
        if (w_pending && axi.w_ready) w_pending = 1'b0;
        @(negedge clk_i);
        axi.aw_valid = aw_pending;
        axi.w_valid = w_pending;
        cycles++;
        if (cycles > WatchdogCycles) begin fail("write command timeout"); return; end
      end
      axi.b_ready = 1'b1; cycles = 0;
      do begin
        @(posedge clk_i); cycles++;
        if (cycles > WatchdogCycles) begin
          fail($sformatf("B timeout address=%08h aw=%0b/%0b w=%0b/%0b b=%0b/%0b",
                         address, axi.aw_valid, axi.aw_ready, axi.w_valid, axi.w_ready,
                         axi.b_valid, axi.b_ready));
          axi.b_ready = 1'b0;
          return;
        end
      end while (!axi.b_valid);
      if (axi.b_resp != expected_resp || axi.b_id != IdWidth'(1)) fail("B response mismatch");
      @(negedge clk_i); axi.b_ready = 1'b0;
    end
  endtask

  task automatic read_beat(input logic [AddrWidth-1:0] address,
                           input logic [2:0] size,
                           input logic [1:0] expected_resp,
                           output logic [DataWidth-1:0] data);
    int unsigned cycles;
    begin
      @(negedge clk_i);
      axi.ar_id = IdWidth'(2); axi.ar_addr = address; axi.ar_len = '0; axi.ar_size = size;
      axi.ar_burst = axi_pkg::BURST_INCR; axi.ar_lock = 1'b0; axi.ar_cache = '0;
      axi.ar_prot = '0; axi.ar_qos = '0; axi.ar_region = '0; axi.ar_user = '0;
      axi.ar_valid = 1'b1; cycles = 0;
      do begin
        @(posedge clk_i); cycles++;
        if (cycles > WatchdogCycles) begin fail("AR timeout"); axi.ar_valid = 1'b0; return; end
      end while (!axi.ar_ready);
      @(negedge clk_i); axi.ar_valid = 1'b0; axi.r_ready = 1'b1; cycles = 0;
      do begin
        @(posedge clk_i); cycles++;
        if (cycles > WatchdogCycles) begin
          fail($sformatf("R timeout address=%08h ar=%0b/%0b r=%0b/%0b",
                         address, axi.ar_valid, axi.ar_ready, axi.r_valid, axi.r_ready));
          axi.r_ready = 1'b0;
          return;
        end
      end while (!axi.r_valid);
      data = axi.r_data;
      if (axi.r_resp != expected_resp || axi.r_id != IdWidth'(2) || !axi.r_last)
        fail("R response mismatch");
      @(negedge clk_i); axi.r_ready = 1'b0;
    end
  endtask

  task automatic write_cfg32(input logic [31:0] offset, input logic [31:0] value);
    logic [DataWidth-1:0] data;
    logic [DataWidth/8-1:0] strobe;
    logic [AddrWidth-1:0] address;
    int unsigned lane;
    begin
      data = '0; strobe = '0;
      address = ManagementBase + offset;
      lane = (address >> 2) % CfgLanes;
      data[lane * 32 +: 32] = value;
      strobe[lane * 4 +: 4] = 4'hf;
      write_beat(address, 3'd2, data, strobe, axi_pkg::RESP_OKAY);
    end
  endtask

  task automatic read_cfg32(input logic [31:0] offset, output logic [31:0] value);
    logic [DataWidth-1:0] data;
    logic [AddrWidth-1:0] address;
    int unsigned lane;
    begin
      address = ManagementBase + offset;
      lane = (address >> 2) % CfgLanes;
      read_beat(address, 3'd2, axi_pkg::RESP_OKAY, data);
      value = data[lane * 32 +: 32];
    end
  endtask

  task automatic check_external_boundaries;
    logic [DataWidth-1:0] data;
    begin
      read_beat(ManagementBase - 8, 3'($clog2(DataWidth / 8)), axi_pkg::RESP_DECERR, data);
      if ($isunknown(data)) fail("window-external read returned unknown data");
      write_beat(ManagementBase + ManagementSize, 3'($clog2(DataWidth / 8)), '0, '1,
                 axi_pkg::RESP_DECERR);
      $display("SOCGEN_AXI_RUNTIME_CONFIG_BOUNDARY_PASS base=%08h end=%08h",
               ManagementBase, ManagementBase + ManagementSize);
    end
  endtask

  initial begin
    logic [31:0] value;
    logic [DataWidth-1:0] data;
    int unsigned cycles;
    done_o = 1'b0; error_o = 1'b0;
    axi.aw_id = '0; axi.aw_addr = '0; axi.aw_len = '0; axi.aw_size = '0;
    axi.aw_burst = axi_pkg::BURST_INCR; axi.aw_lock = 1'b0; axi.aw_cache = '0;
    axi.aw_prot = '0; axi.aw_qos = '0; axi.aw_region = '0; axi.aw_atop = '0;
    axi.aw_user = '0; axi.aw_valid = 1'b0; axi.w_data = '0; axi.w_strb = '0;
    axi.w_last = 1'b0; axi.w_user = '0; axi.w_valid = 1'b0; axi.b_ready = 1'b0;
    axi.ar_id = '0; axi.ar_addr = '0; axi.ar_len = '0; axi.ar_size = '0;
    axi.ar_burst = axi_pkg::BURST_INCR; axi.ar_lock = 1'b0; axi.ar_cache = '0;
    axi.ar_prot = '0; axi.ar_qos = '0; axi.ar_region = '0; axi.ar_user = '0;
    axi.ar_valid = 1'b0; axi.r_ready = 1'b0;
    wait (rst_ni === 1'b1);
    repeat (8) @(posedge clk_i);

    read_cfg32(32'(ocn_cfg_pkg::OCN_CFG_ID_ADDR), value);
    if (value != ocn_cfg_pkg::OCN_CFG_ID_VALUE) fail("configuration ID mismatch");
    read_cfg32(32'(ocn_cfg_pkg::OCN_CFG_VERSION_ADDR), value);
    if (value != ocn_cfg_pkg::OCN_CFG_VERSION_VALUE) fail("configuration version mismatch");
    read_beat(ManagementBase + ManagementSize - 4, 3'd2, axi_pkg::RESP_SLVERR, data);
    write_beat(ManagementBase + ManagementSize - 4, 3'd2, '0, '1, axi_pkg::RESP_SLVERR);
    if (!ExternalBoundaryAfterEnable) check_external_boundaries();
    if (TestBootInvariant) begin
      int unsigned boot_word;
      logic [31:0] boot_bit;
      if (BootRegionIndex >= NumRegions) begin
        fail("boot invariant region index out of range");
      end else begin
        boot_word = BootRegionIndex / 32;
        boot_bit = 32'h1 << (BootRegionIndex % 32);

        // An atomic image may never remove the execution region used to run
        // the management sequence.
        write_cfg32(32'(ocn_cfg_pkg::OCN_CFG_ACL_ALLOW_BASE) +
                    (MasterIndex * AclWords + boot_word) * 4, 32'h0);
        write_cfg32(32'(ocn_cfg_pkg::OCN_CFG_CTRL_ADDR), 32'h0000_0007);
        read_cfg32(32'(ocn_cfg_pkg::OCN_CFG_STATUS_ADDR), value);
        if (!value[ocn_cfg_pkg::OCN_STATUS_APPLY_ERROR_BIT] ||
            value[ocn_cfg_pkg::OCN_STATUS_APPLY_BIT])
          fail("clearing boot ACL was not rejected");
        write_cfg32(32'(ocn_cfg_pkg::OCN_CFG_CTRL_ADDR), 32'h0000_0011);
        write_cfg32(32'(ocn_cfg_pkg::OCN_CFG_ACL_ALLOW_BASE) +
                    (MasterIndex * AclWords + boot_word) * 4, boot_bit);

        // The management master must also remain admitted by source QoS until
        // software has issued RESUME.
        write_cfg32(32'(ocn_cfg_pkg::OCN_CFG_QOS_SOURCE_BASE) + MasterIndex * 4, 32'h1);
        write_cfg32(32'(ocn_cfg_pkg::OCN_CFG_CTRL_ADDR), 32'h0000_0007);
        read_cfg32(32'(ocn_cfg_pkg::OCN_CFG_STATUS_ADDR), value);
        if (!value[ocn_cfg_pkg::OCN_STATUS_APPLY_ERROR_BIT] ||
            value[ocn_cfg_pkg::OCN_STATUS_APPLY_BIT])
          fail("gating boot master was not rejected");
        write_cfg32(32'(ocn_cfg_pkg::OCN_CFG_CTRL_ADDR), 32'h0000_0011);
        write_cfg32(32'(ocn_cfg_pkg::OCN_CFG_QOS_SOURCE_BASE) + MasterIndex * 4, 32'h0);
        $display("SOCGEN_AXI_RUNTIME_CONFIG_BOOT_INVARIANT_PASS master=%0d region=%0d",
                 MasterIndex, BootRegionIndex);
      end
    end
    for (int unsigned word = 0; word < AclWords; word++) begin
      write_cfg32(32'(ocn_cfg_pkg::OCN_CFG_ACL_ALLOW_BASE) +
                  (MasterIndex * AclWords + word) * 4,
                  acl_word_mask(word));
    end
    write_cfg32(32'(ocn_cfg_pkg::OCN_CFG_CTRL_ADDR), 32'h0000_0007);
    cycles = 0;
    do begin
      read_cfg32(32'(ocn_cfg_pkg::OCN_CFG_STATUS_ADDR), value);
      cycles++;
      if (cycles > WatchdogCycles) begin fail("configuration apply timeout"); break; end
    end while (value[ocn_cfg_pkg::OCN_STATUS_APPLY_BIT] ||
               !value[ocn_cfg_pkg::OCN_STATUS_IDLE_BIT]);
    write_cfg32(32'(ocn_cfg_pkg::OCN_CFG_CTRL_ADDR), 32'h0000_0001);
    // A secure cold boot starts with the data fabric disabled, so accesses
    // outside the management aperture are meaningful only after this point.
    if (ExternalBoundaryAfterEnable) check_external_boundaries();
    $display("SOCGEN_AXI_RUNTIME_CONFIG_BOOT_PASS id=%08h version=%08h regions=%0d",
             ocn_cfg_pkg::OCN_CFG_ID_VALUE, ocn_cfg_pkg::OCN_CFG_VERSION_VALUE, NumRegions);

    for (int unsigned iteration = 0; iteration < Iterations; iteration++) begin
      write_beat(DataAddress, 3'($clog2(DataWidth / 8)), DataValue, '1, axi_pkg::RESP_OKAY);
      read_beat(DataAddress, 3'($clog2(DataWidth / 8)), axi_pkg::RESP_OKAY, data);
      if (data != DataValue) fail("data readback mismatch");
    end
    done_o = 1'b1;
    $display("SOCGEN_AXI_RUNTIME_CONFIG_DATA_PASS iterations=%0d", Iterations);
  end
endmodule
