module ocn_shared_xbar #(
  parameter int unsigned NumMasters = 3,
  parameter int unsigned NumTargets = 7,
  parameter int unsigned NumAddrRules = NumTargets,
  parameter int unsigned AddrWidth = 32,
  parameter int unsigned DataWidth = 32,
  parameter int unsigned MasterIdWidth = 4,
  parameter int unsigned UserWidth = 1,
  parameter int unsigned MaxMasterTransactions = 8,
  parameter int unsigned MaxTargetTransactions = 4,
  parameter logic [9:0] LatencyMode = axi_pkg::CUT_ALL_AX,
  parameter type rule_t = axi_pkg::xbar_rule_32_t
) (
  input logic clk_i,
  input logic rst_ni,
  AXI_BUS.Slave masters [NumMasters-1:0],
  AXI_BUS.Master targets [NumTargets-1:0],
  input rule_t [NumAddrRules-1:0] addr_map_i
);

`ifdef OCN_DIAG_XBAR_CUT_ALL_PORTS
  localparam logic [9:0] EffectiveLatencyMode = axi_pkg::CUT_ALL_PORTS;
`else
  localparam logic [9:0] EffectiveLatencyMode = LatencyMode;
`endif

  function automatic axi_pkg::xbar_cfg_t build_xbar_cfg();
    axi_pkg::xbar_cfg_t config_value;
    config_value = '0;
    config_value.NoSlvPorts = NumMasters;
    config_value.NoMstPorts = NumTargets;
    config_value.MaxMstTrans = MaxMasterTransactions;
    config_value.MaxSlvTrans = MaxTargetTransactions;
    config_value.FallThrough = 1'b0;
    config_value.LatencyMode = EffectiveLatencyMode;
    config_value.PipelineStages = 0;
    config_value.AxiIdWidthSlvPorts = MasterIdWidth;
    config_value.AxiIdUsedSlvPorts = MasterIdWidth;
    config_value.UniqueIds = 1'b0;
    config_value.AxiAddrWidth = AddrWidth;
    config_value.AxiDataWidth = DataWidth;
    config_value.NoAddrRules = NumAddrRules;
    return config_value;
  endfunction

  localparam axi_pkg::xbar_cfg_t XbarCfg = build_xbar_cfg();

  logic [NumMasters-1:0] default_target_enable;
  logic [NumMasters-1:0][((NumTargets > 1) ? $clog2(NumTargets) : 1)-1:0]
      default_target;

  assign default_target_enable = '0;
  assign default_target = '0;

  axi_xbar_intf #(
    .AXI_USER_WIDTH(UserWidth),
    .Cfg(XbarCfg),
    .ATOPS(1'b0),
    .rule_t(rule_t)
  ) i_axi_xbar (
    .clk_i(clk_i),
    .rst_ni(rst_ni),
    .test_i(1'b0),
    .slv_ports(masters),
    .mst_ports(targets),
    .addr_map_i(addr_map_i),
    .en_default_mst_port_i(default_target_enable),
    .default_mst_port_i(default_target)
  );

endmodule
