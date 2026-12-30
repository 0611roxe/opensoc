// Fabric-side source reset isolation. During Drop, responses belonging to a
// reset source are consumed locally; new requests remain blocked until the
// downstream response path has been quiet for several fabric cycles.
module ocn_axi_source_isolation (
  input logic clk_i,
  input logic fabric_rst_ni,
  input logic source_rst_ni,
  AXI_BUS.Slave upstream_axi,
  AXI_BUS.Master downstream_axi
);
  typedef enum logic {Drop, Active} state_t;
  state_t state_q;
  logic [2:0] quiet_cycles_q;
  logic [7:0] write_inflight_q;
  logic [7:0] read_inflight_q;
  logic response_active;
  logic aw_fire, b_fire, ar_fire, rlast_fire;

  assign response_active = downstream_axi.b_valid || downstream_axi.r_valid;
  assign aw_fire = downstream_axi.aw_valid && downstream_axi.aw_ready;
  assign b_fire = downstream_axi.b_valid && downstream_axi.b_ready;
  assign ar_fire = downstream_axi.ar_valid && downstream_axi.ar_ready;
  assign rlast_fire = downstream_axi.r_valid && downstream_axi.r_ready && downstream_axi.r_last;

  always_ff @(posedge clk_i or negedge fabric_rst_ni) begin
    if (!fabric_rst_ni) begin
      state_q <= Drop;
      quiet_cycles_q <= '0;
      write_inflight_q <= '0;
      read_inflight_q <= '0;
    end else begin
      case ({aw_fire, b_fire})
        2'b10: write_inflight_q <= write_inflight_q + 1'b1;
        2'b01: write_inflight_q <= write_inflight_q - 1'b1;
        default: ;
      endcase
      case ({ar_fire, rlast_fire})
        2'b10: read_inflight_q <= read_inflight_q + 1'b1;
        2'b01: read_inflight_q <= read_inflight_q - 1'b1;
        default: ;
      endcase
      if (!source_rst_ni) begin
        state_q <= Drop;
        quiet_cycles_q <= '0;
      end else begin
      case (state_q)
        Drop: begin
          if (write_inflight_q != 0 || read_inflight_q != 0 || response_active) begin
            quiet_cycles_q <= '0;
          end else if (quiet_cycles_q == 3) begin
            state_q <= Active;
          end else begin
            quiet_cycles_q <= quiet_cycles_q + 1'b1;
          end
        end
        default: begin
          state_q <= Active;
          quiet_cycles_q <= '0;
        end
      endcase
      end
    end
  end

  always_comb begin
    downstream_axi.aw_id = upstream_axi.aw_id;
    downstream_axi.aw_addr = upstream_axi.aw_addr;
    downstream_axi.aw_len = upstream_axi.aw_len;
    downstream_axi.aw_size = upstream_axi.aw_size;
    downstream_axi.aw_burst = upstream_axi.aw_burst;
    downstream_axi.aw_lock = upstream_axi.aw_lock;
    downstream_axi.aw_cache = upstream_axi.aw_cache;
    downstream_axi.aw_prot = upstream_axi.aw_prot;
    downstream_axi.aw_qos = upstream_axi.aw_qos;
    downstream_axi.aw_region = upstream_axi.aw_region;
    downstream_axi.aw_atop = upstream_axi.aw_atop;
    downstream_axi.aw_user = upstream_axi.aw_user;
    downstream_axi.aw_valid = source_rst_ni && (state_q == Active) && upstream_axi.aw_valid;
    upstream_axi.aw_ready = source_rst_ni && (state_q == Active) && downstream_axi.aw_ready;

    downstream_axi.w_data = upstream_axi.w_data;
    downstream_axi.w_strb = upstream_axi.w_strb;
    downstream_axi.w_last = upstream_axi.w_last;
    downstream_axi.w_user = upstream_axi.w_user;
    downstream_axi.w_valid = source_rst_ni && (state_q == Active) && upstream_axi.w_valid;
    upstream_axi.w_ready = source_rst_ni && (state_q == Active) && downstream_axi.w_ready;

    upstream_axi.b_id = downstream_axi.b_id;
    upstream_axi.b_resp = downstream_axi.b_resp;
    upstream_axi.b_user = downstream_axi.b_user;
    upstream_axi.b_valid = source_rst_ni && (state_q == Active) && downstream_axi.b_valid;
    downstream_axi.b_ready = (source_rst_ni && state_q == Active) ? upstream_axi.b_ready : 1'b1;

    downstream_axi.ar_id = upstream_axi.ar_id;
    downstream_axi.ar_addr = upstream_axi.ar_addr;
    downstream_axi.ar_len = upstream_axi.ar_len;
    downstream_axi.ar_size = upstream_axi.ar_size;
    downstream_axi.ar_burst = upstream_axi.ar_burst;
    downstream_axi.ar_lock = upstream_axi.ar_lock;
    downstream_axi.ar_cache = upstream_axi.ar_cache;
    downstream_axi.ar_prot = upstream_axi.ar_prot;
    downstream_axi.ar_qos = upstream_axi.ar_qos;
    downstream_axi.ar_region = upstream_axi.ar_region;
    downstream_axi.ar_user = upstream_axi.ar_user;
    downstream_axi.ar_valid = source_rst_ni && (state_q == Active) && upstream_axi.ar_valid;
    upstream_axi.ar_ready = source_rst_ni && (state_q == Active) && downstream_axi.ar_ready;

    upstream_axi.r_id = downstream_axi.r_id;
    upstream_axi.r_data = downstream_axi.r_data;
    upstream_axi.r_resp = downstream_axi.r_resp;
    upstream_axi.r_last = downstream_axi.r_last;
    upstream_axi.r_user = downstream_axi.r_user;
    upstream_axi.r_valid = source_rst_ni && (state_q == Active) && downstream_axi.r_valid;
    downstream_axi.r_ready = (source_rst_ni && state_q == Active) ? upstream_axi.r_ready : 1'b1;
  end
endmodule
