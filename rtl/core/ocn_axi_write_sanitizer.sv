// Per-source AXI write firewall. It buffers a full legal W sequence before
// forwarding its AW, preventing malformed writes from allocating shared-xbar
// state. Reads do not need WLAST validation and remain an independent direct
// multi-outstanding path.
module ocn_axi_write_sanitizer #(
  parameter int unsigned AddrWidth = 32,
  parameter int unsigned DataWidth = 64,
  parameter int unsigned IdWidth = 5,
  parameter int unsigned UserWidth = 1
) (
  input logic clk_i,
  input logic rst_ni,
  AXI_BUS.Slave upstream_axi,
  AXI_BUS.Master downstream_axi
);
  typedef enum logic [2:0] {Idle, CollectW, ForwardAw, ForwardW, ForwardB,
                            ErrorB} state_t;
  state_t state_q;
  logic [IdWidth-1:0] aw_id_q, ar_id_q;
  logic [AddrWidth-1:0] aw_addr_q, ar_addr_q;
  logic [7:0] aw_len_q, ar_len_q, beat_index_q;
  logic [2:0] aw_size_q, ar_size_q;
  logic [1:0] aw_burst_q, ar_burst_q;
  logic aw_lock_q, ar_lock_q;
  logic [3:0] aw_cache_q, ar_cache_q, aw_qos_q, ar_qos_q, aw_region_q, ar_region_q;
  logic [2:0] aw_prot_q, ar_prot_q;
  logic [5:0] aw_atop_q;
  logic [UserWidth-1:0] aw_user_q, ar_user_q;
  logic [DataWidth-1:0] wdata_mem [0:255];
  logic [DataWidth/8-1:0] wstrb_mem [0:255];
  logic [UserWidth-1:0] wuser_mem [0:255];

  always_comb begin
    upstream_axi.aw_ready = (state_q == Idle);
    upstream_axi.w_ready = (state_q == CollectW);
    // AXI read and write channels are independent. Keeping the read path free
    // of write state also avoids a ready/valid loop through an attached master.
    upstream_axi.ar_ready = downstream_axi.ar_ready;
    upstream_axi.b_id = aw_id_q;
    upstream_axi.b_resp = axi_pkg::RESP_SLVERR;
    upstream_axi.b_user = '0;
    upstream_axi.b_valid = (state_q == ErrorB) || ((state_q == ForwardB) && downstream_axi.b_valid);
    if (state_q == ForwardB) begin
      upstream_axi.b_id = downstream_axi.b_id;
      upstream_axi.b_resp = downstream_axi.b_resp;
      upstream_axi.b_user = downstream_axi.b_user;
    end
    upstream_axi.r_id = downstream_axi.r_id;
    upstream_axi.r_data = downstream_axi.r_data;
    upstream_axi.r_resp = downstream_axi.r_resp;
    upstream_axi.r_last = downstream_axi.r_last;
    upstream_axi.r_user = downstream_axi.r_user;
    upstream_axi.r_valid = downstream_axi.r_valid;

    downstream_axi.aw_id = aw_id_q;
    downstream_axi.aw_addr = aw_addr_q;
    downstream_axi.aw_len = aw_len_q;
    downstream_axi.aw_size = aw_size_q;
    downstream_axi.aw_burst = aw_burst_q;
    downstream_axi.aw_lock = aw_lock_q;
    downstream_axi.aw_cache = aw_cache_q;
    downstream_axi.aw_prot = aw_prot_q;
    downstream_axi.aw_qos = aw_qos_q;
    downstream_axi.aw_region = aw_region_q;
    downstream_axi.aw_atop = aw_atop_q;
    downstream_axi.aw_user = aw_user_q;
    downstream_axi.aw_valid = (state_q == ForwardAw);
    downstream_axi.w_data = wdata_mem[beat_index_q];
    downstream_axi.w_strb = wstrb_mem[beat_index_q];
    downstream_axi.w_last = (beat_index_q == aw_len_q);
    downstream_axi.w_user = wuser_mem[beat_index_q];
    downstream_axi.w_valid = (state_q == ForwardW);
    downstream_axi.b_ready = (state_q == ForwardB) && upstream_axi.b_ready;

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
    downstream_axi.ar_valid = upstream_axi.ar_valid;
    downstream_axi.r_ready = upstream_axi.r_ready;
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q <= Idle;
      aw_id_q <= '0; aw_addr_q <= '0; aw_len_q <= '0; aw_size_q <= '0; aw_burst_q <= '0;
      aw_lock_q <= '0; aw_cache_q <= '0; aw_prot_q <= '0; aw_qos_q <= '0; aw_region_q <= '0;
      aw_atop_q <= '0; aw_user_q <= '0; ar_id_q <= '0; ar_addr_q <= '0; ar_len_q <= '0;
      ar_size_q <= '0; ar_burst_q <= '0; ar_lock_q <= '0; ar_cache_q <= '0; ar_prot_q <= '0;
      ar_qos_q <= '0; ar_region_q <= '0; ar_user_q <= '0; beat_index_q <= '0;
    end else begin
      unique case (state_q)
        Idle: begin
          if (upstream_axi.aw_valid && upstream_axi.aw_ready) begin
            aw_id_q <= upstream_axi.aw_id; aw_addr_q <= upstream_axi.aw_addr; aw_len_q <= upstream_axi.aw_len;
            aw_size_q <= upstream_axi.aw_size; aw_burst_q <= upstream_axi.aw_burst; aw_lock_q <= upstream_axi.aw_lock;
            aw_cache_q <= upstream_axi.aw_cache; aw_prot_q <= upstream_axi.aw_prot; aw_qos_q <= upstream_axi.aw_qos;
            aw_region_q <= upstream_axi.aw_region; aw_atop_q <= upstream_axi.aw_atop; aw_user_q <= upstream_axi.aw_user;
            beat_index_q <= '0; state_q <= CollectW;
        end
        end
        CollectW: if (upstream_axi.w_valid && upstream_axi.w_ready) begin
          wdata_mem[beat_index_q] <= upstream_axi.w_data;
          wstrb_mem[beat_index_q] <= upstream_axi.w_strb;
          wuser_mem[beat_index_q] <= upstream_axi.w_user;
          if (upstream_axi.w_last != (beat_index_q == aw_len_q)) state_q <= ErrorB;
          else if (beat_index_q == aw_len_q) begin beat_index_q <= '0; state_q <= ForwardAw; end
          else beat_index_q <= beat_index_q + 1'b1;
        end
        ForwardAw: if (downstream_axi.aw_valid && downstream_axi.aw_ready) begin beat_index_q <= '0; state_q <= ForwardW; end
        ForwardW: if (downstream_axi.w_valid && downstream_axi.w_ready) begin
          if (beat_index_q == aw_len_q) state_q <= ForwardB;
          else beat_index_q <= beat_index_q + 1'b1;
        end
        ForwardB: if (downstream_axi.b_valid && downstream_axi.b_ready) state_q <= Idle;
        ErrorB: if (upstream_axi.b_ready) state_q <= Idle;
        default: state_q <= Idle;
      endcase
    end
  end
endmodule
