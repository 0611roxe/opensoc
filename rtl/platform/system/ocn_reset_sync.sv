module ocn_reset_sync (
  input  logic clk_i,
  input  logic arst_ni,
  output logic rst_ni
);
  // Tell implementation and CDC analysis that this is the two-flop
  // asynchronous-assert/synchronous-release reset synchronizer.
  (* ASYNC_REG = "TRUE" *) logic [1:0] sync_q;

  always_ff @(posedge clk_i or negedge arst_ni) begin
    if (!arst_ni)
      sync_q <= '0;
    else
      sync_q <= {sync_q[0], 1'b1};
  end

  assign rst_ni = sync_q[1];
endmodule
