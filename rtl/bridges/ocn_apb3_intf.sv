// Minimal APB3 signal set. APB3 has no APB4 PSTRB or PPROT sideband signals.
interface OCN_APB3 #(
  parameter int unsigned ADDR_WIDTH = 32,
  parameter int unsigned DATA_WIDTH = 32
);
  logic [ADDR_WIDTH-1:0] paddr;
  logic psel;
  logic penable;
  logic pwrite;
  logic [DATA_WIDTH-1:0] pwdata;
  logic pready;
  logic [DATA_WIDTH-1:0] prdata;
  logic pslverr;

  modport Master (
    output paddr, psel, penable, pwrite, pwdata,
    input pready, prdata, pslverr
  );
  modport Slave (
    input paddr, psel, penable, pwrite, pwdata,
    output pready, prdata, pslverr
  );
endinterface
