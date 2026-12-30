module ocn_acl_region_policy #(
  parameter int unsigned NumMasters = 3,
  parameter int unsigned NumRegions = 7,
  parameter int unsigned AddrWidth  = 32,
  parameter int unsigned TargetIdxWidth = (NumRegions > 1) ? $clog2(NumRegions) : 1,
  parameter int unsigned MasterIdxWidth = (NumMasters > 1) ? $clog2(NumMasters) : 1
) (
  input  logic [MasterIdxWidth-1:0]                 master_idx_i,
  input  logic [AddrWidth-1:0]                      addr_i,
  input  logic [NumRegions-1:0][AddrWidth-1:0]      region_start_i,
  input  logic [NumRegions-1:0][AddrWidth-1:0]      region_end_i,
  input  logic [NumRegions-1:0][TargetIdxWidth-1:0] region_target_i,
  input  logic [NumMasters-1:0][NumRegions-1:0]     acl_mask_i,
  output logic                                       decode_hit_o,
  output logic                                       access_allowed_o,
  output logic                                       decode_error_o,
  output logic                                       access_error_o,
  output logic [TargetIdxWidth-1:0]                 target_idx_o
);

  logic [NumRegions-1:0] region_hit;

  always_comb begin
    decode_hit_o      = 1'b0;
    access_allowed_o  = 1'b0;
    target_idx_o      = '0;

    // Later rules win. This matches the PULP AXI xbar address-map priority.
    for (int unsigned region = 0; region < NumRegions; region++) begin
      region_hit[region] = (addr_i >= region_start_i[region]) &&
                           (addr_i < region_end_i[region]);
      if (region_hit[region]) begin
        decode_hit_o = 1'b1;
        target_idx_o = region_target_i[region];
        if (int'(master_idx_i) < NumMasters) begin
          access_allowed_o = acl_mask_i[master_idx_i][region];
        end
      end
    end

    decode_error_o = !decode_hit_o;
    access_error_o = decode_hit_o && !access_allowed_o;
  end

endmodule
