interface OCN_AHB_LITE #(
  parameter int unsigned ADDR_WIDTH = 32,
  parameter int unsigned DATA_WIDTH = 32
);
  // Simulation agents use these alongside the bus signals. RTL does not
  // consume them, so existing interface users remain source-compatible.
  logic hclk;
  logic hreset_n;
  logic [ADDR_WIDTH-1:0] haddr;
  logic [1:0] htrans;
  logic [2:0] hburst;
  logic hwrite;
  logic [2:0] hsize;
  logic [3:0] hprot;
  logic [DATA_WIDTH-1:0] hwdata;
  logic hready;
  logic [DATA_WIDTH-1:0] hrdata;
  logic hresp;

  modport Master (
    output haddr, htrans, hburst, hwrite, hsize, hprot, hwdata,
    input hclk, hreset_n, hready, hrdata, hresp
  );
  modport Slave (
    input haddr, htrans, hburst, hwrite, hsize, hprot, hwdata,
    input hclk, hreset_n,
    output hready, hrdata, hresp
  );
endinterface
