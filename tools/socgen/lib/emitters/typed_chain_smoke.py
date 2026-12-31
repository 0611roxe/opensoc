"""Render the typed chain smoke test and its traffic, clocks and reset sequencing."""

from socgen.lib.emitters.typed_chain_common import axi_decl, fail_emit, integer
from socgen.lib.support import (
    chomp,
    has_value,
    index_of,
    lookup,
    stringify,
)

CHAIN_SMOKE = """// Generated typed-chain elaboration smoke. Do not edit.
module socgen_{config}_typed_chain_smoke;
{clock_reset}
{runtime_source_clock}
{runtime_target_clock}
{declarations}
{runtime_declarations}
  socgen_{config}_typed_fabric_top i_typed_fabric (
    {top_ports}
  );
{runtime_instances}
  initial begin
{reset_sequence}
    {completion}
  end
  initial begin
    #(64\'d{watchdog_ns});
    $fatal(1, "typed generated composition runtime watchdog expired");
  end
endmodule
"""


def clock_and_reset(management_runtime):
    if has_value(management_runtime):
        clock_reset_declarations = chomp(
            """logic clk = 1\'b0;
logic management_clk = 1\'b0;
logic fabric_rst_n = 1\'b0;
logic management_rst_n = 1\'b0;
integer fabric_half_period_ns = 5;
integer management_half_period_ns = 7;
integer management_phase_ns = 0;
integer por_mode = 0;
integer por_skew_cycles = 4;
initial begin
  void\'($value$plusargs("FABRIC_HALF_PERIOD_NS=%d", fabric_half_period_ns));
  if (fabric_half_period_ns < 1) $fatal(1, "FABRIC_HALF_PERIOD_NS must be positive");
  forever #(fabric_half_period_ns) clk = ~clk;
end
initial begin
  void\'($value$plusargs("MANAGEMENT_HALF_PERIOD_NS=%d", management_half_period_ns));
  void\'($value$plusargs("MANAGEMENT_PHASE_NS=%d", management_phase_ns));
  if (management_half_period_ns < 1 || management_phase_ns < 0)
    $fatal(1, "management clock period/phase is invalid");
  #(management_phase_ns);
  forever #(management_half_period_ns) management_clk = ~management_clk;
end
"""
        )
    else:
        clock_reset_declarations = chomp(
            "logic clk = 1'b0;\nlogic rst_n = 1'b0;\nalways #5 clk = ~clk;\n"
        )
    if has_value(management_runtime):
        reset_sequence = chomp(
            """void'($value$plusargs(\"POR_MODE=%d\", por_mode));
void'($value$plusargs(\"POR_SKEW_CYCLES=%d\", por_skew_cycles));
if (por_mode < 0 || por_mode > 2 || por_skew_cycles < 0)
  $fatal(1, \"POR_MODE/POR_SKEW_CYCLES is invalid\");
repeat (4) @(posedge clk);
case (por_mode)
  0: begin
    fabric_rst_n = 1'b1;
    management_rst_n = 1'b1;
  end
  1: begin
    fabric_rst_n = 1'b1;
    repeat (por_skew_cycles) @(posedge clk);
    management_rst_n = 1'b1;
  end
  2: begin
    management_rst_n = 1'b1;
    repeat (por_skew_cycles) @(posedge management_clk);
    fabric_rst_n = 1'b1;
  end
endcase
"""
        )
    else:
        reset_sequence = chomp("repeat (4) @(posedge clk);\nrst_n = 1'b1;\n")
    return clock_reset_declarations, reset_sequence


def emit_smoke(
    config_name,
    masters,
    targets,
    master_plans,
    target_plans,
    fabric,
    regions,
    island_by_target,
    management,
    runtime,
    runtime_iterations,
    runtime_profile,
):
    declarations = []
    runtime_mode = stringify(runtime_profile.get("runtime_mode", "sequential"))
    runtime_window = integer(
        runtime_profile.get("runtime_window", 1), "verification.runtime_window"
    )
    runtime_burst_length = integer(
        runtime_profile.get("runtime_burst_length", 1), "verification.runtime_burst_length"
    )
    runtime_target_stall = integer(
        runtime_profile.get("runtime_target_stall_cycles", 0),
        "verification.runtime_target_stall_cycles",
    )
    runtime_response_backpressure = integer(
        runtime_profile.get("runtime_response_backpressure_period", 0),
        "verification.runtime_response_backpressure_period",
    )
    runtime_aw_w_gap = integer(
        runtime_profile.get("runtime_aw_w_gap_cycles", 0), "verification.runtime_aw_w_gap_cycles"
    )
    runtime_response_backpressure_cycles = integer(
        runtime_profile.get("runtime_response_backpressure_cycles", 0),
        "verification.runtime_response_backpressure_cycles",
    )
    outstanding_runtime = runtime_mode in ["outstanding_read", "outstanding_write"]
    protocol_runtime = runtime_mode == "write_protocol"
    performance_runtime = outstanding_runtime or protocol_runtime
    performance_target_cdc = performance_runtime and any(
        "axi_target_cdc" in plan["target_adapters"] for plan in target_plans
    )
    if has_value(management.get("enabled", False)):
        management_master_names = management["authorized_masters"]
    else:
        management_master_names = []

    def render_management_async_master_name(plan):
        endpoint = masters[plan["id"]]
        if endpoint["name"] not in management_master_names:
            return None
        if "axi_ingress_cdc" not in plan["ingress_adapters"]:
            return None
        return endpoint["name"]

    management_async_master_names = [
        entry
        for entry in (render_management_async_master_name(plan) for plan in master_plans)
        if entry is not None and entry is not False
    ]
    management_runtime = management.get("enabled", False) is True
    if has_value(management_runtime):
        fabric_reset = "fabric_rst_n"
    else:
        fabric_reset = "rst_n"
    top_ports = [
        ".fabric_clk_i(clk)",
        f".fabric_rst_ni({stringify(fabric_reset)})",
        ".cfg_awaddr_i('0)",
        ".cfg_awvalid_i(1'b0)",
        ".cfg_awready_o()",
        ".cfg_wdata_i('0)",
        ".cfg_wstrb_i('0)",
        ".cfg_wvalid_i(1'b0)",
        ".cfg_wready_o()",
        ".cfg_bresp_o()",
        ".cfg_bvalid_o()",
        ".cfg_bready_i(1'b0)",
        ".cfg_araddr_i('0)",
        ".cfg_arvalid_i(1'b0)",
        ".cfg_arready_o()",
        ".cfg_rdata_o()",
        ".cfg_rresp_o()",
        ".cfg_rvalid_o()",
        ".cfg_rready_i(1'b0)",
        ".fabric_enable_o()",
        ".quiesce_o()",
        ".cfg_apply_pulse_o()",
        ".fabric_idle_o()",
        ".master_cfg_o()",
        ".decerr_count_o()",
        ".master_cdc_high_water_o(master_cdc_high_water)",
        ".target_cdc_high_water_o(target_cdc_high_water)",
        ".target_queue_high_water_o(target_queue_high_water)",
    ]
    declarations.append(
        f"  logic [{stringify(len(master_plans) - 1)}:0][31:0] master_cdc_high_water;"
    )
    declarations.append(
        f"  logic [{stringify(len(target_plans) - 1)}:0][31:0] target_cdc_high_water;"
    )
    declarations.append(
        f"  logic [{stringify(len(target_plans) - 1)}:0][31:0] target_queue_high_water;"
    )
    for plan in master_plans:
        id_ = plan["id"]
        endpoint = masters[id_]
        protocol = stringify(endpoint["protocol"])
        declarations.append(
            f"  OCN_AHB_LITE #(.ADDR_WIDTH(32), .DATA_WIDTH(32)) master_{stringify(id_)}_endpoint ();"
            if protocol == "ahb_lite"
            else axi_decl(
                f"master_{stringify(id_)}_endpoint", endpoint["data_width"], endpoint["id_width"]
            )
        )
        if endpoint["name"] in management_async_master_names:
            endpoint_clock = "management_clk"
        elif has_value(performance_runtime):
            endpoint_clock = "runtime_source_clk"
        else:
            endpoint_clock = "clk"
        if endpoint["name"] in management_async_master_names:
            endpoint_reset = "management_rst_n"
        else:
            endpoint_reset = fabric_reset
        top_ports.extend(
            [
                f".master_{stringify(id_)}_clk_i({stringify(endpoint_clock)})",
                f".master_{stringify(id_)}_rst_ni({stringify(endpoint_reset)})",
                f".master_{stringify(id_)}(master_{stringify(id_)}_endpoint)",
            ]
        )
    for plan in target_plans:
        id_ = plan["id"]
        endpoint = targets[id_]
        protocol = stringify(endpoint["protocol"])
        island = lookup(island_by_target, id_)
        if has_value(island):
            endpoint_suffix = f" [{stringify(len(island['peripherals']) - 1)}:0]"
        else:
            endpoint_suffix = ""
        if protocol == "axi4":
            declarations.append(
                axi_decl(
                    f"target_{stringify(id_)}_endpoint",
                    endpoint["data_width"],
                    endpoint.get("id_width", 0),
                )
            )
        elif protocol == "ahb_lite":
            declarations.append(
                f"  OCN_AHB_LITE #(.ADDR_WIDTH(32), .DATA_WIDTH(32)) target_{stringify(id_)}_endpoint ();"
            )
        elif protocol == "apb3":
            declarations.append(
                f"  OCN_APB3 #(.ADDR_WIDTH(32), .DATA_WIDTH(32)) target_{stringify(id_)}_endpoint{stringify(endpoint_suffix)} ();"
            )
        elif protocol == "apb4":
            declarations.append(
                f"  APB #(.ADDR_WIDTH(32), .DATA_WIDTH(32)) target_{stringify(id_)}_endpoint{stringify(endpoint_suffix)} ();"
            )
        if performance_runtime and "axi_target_cdc" in plan["target_adapters"]:
            endpoint_clock = "runtime_target_clk"
        else:
            endpoint_clock = "clk"
        top_ports.extend(
            [
                f".target_{stringify(id_)}_clk_i({stringify(endpoint_clock)})",
                f".target_{stringify(id_)}_rst_ni({stringify(fabric_reset)})",
                f".target_{stringify(id_)}(target_{stringify(id_)}_endpoint)",
            ]
        )
    runtime_declarations = ""
    runtime_instances = ""
    runtime_watchdog_ns = max(
        [
            2000000,
            runtime_iterations
            * runtime_burst_length
            * (runtime_target_stall + runtime_window + 100)
            * 10,
        ]
    )
    runtime_completion = f"""repeat (4) @(posedge clk);
$display("SOCGEN_TYPED_CHAIN_SMOKE_PASS masters={len(master_plans)} targets={len(target_plans)}");
$finish;
"""
    if has_value(runtime):

        def render_runtime_master(plan):
            endpoint = masters[plan["id"]]
            management_authorized = (
                not has_value(management.get("enabled", False))
                or endpoint["name"] in management["authorized_masters"]
            )
            return (
                management_authorized
                and stringify(endpoint["protocol"]) == "axi4"
                and (
                    integer(endpoint["data_width"], "runtime master width") == fabric["data_width"]
                )
                and (integer(endpoint["id_width"], "runtime master ID") == fabric["local_id_width"])
            )

        runtime_master = next((plan for plan in master_plans if render_runtime_master(plan)), None)
        if not has_value(runtime_master):
            fail_emit("typed runtime requires one native fabric-width AXI master")
        master_id = runtime_master["id"]
        master_index = index_of(master_plans, runtime_master)
        management_async_runtime = masters[master_id]["name"] in management_async_master_names
        if has_value(management_async_runtime):
            runtime_clock = "management_clk"
        elif has_value(performance_runtime):
            runtime_clock = "runtime_source_clk"
        else:
            runtime_clock = "clk"
        if has_value(management_async_runtime):
            runtime_reset = "management_rst_n"
        else:
            runtime_reset = fabric_reset
        selected_region = runtime_profile.get("runtime_region")
        if has_value(selected_region):
            runtime_region = next(
                (region for region in regions if region["name"] == selected_region), None
            )
        else:

            def render_runtime_region(region):
                endpoint = targets[region["target"]]
                return master_id in region["access"] and stringify(endpoint["protocol"]) == "axi4"

            runtime_region = next(
                (region for region in regions if render_runtime_region(region)), None
            )
        if selected_region and (not has_value(runtime_region)):
            fail_emit(f"typed runtime region {stringify(selected_region)} is absent")
        if not has_value(runtime_region):
            fail_emit(f"typed runtime master {stringify(master_id)} lacks a target region")
        if master_id not in runtime_region["access"]:
            fail_emit(
                f"typed runtime master {stringify(master_id)} cannot access region {runtime_region['name']}"
            )
        boot_invariant = management.get("enabled", False) and bool(management["boot_regions"])
        if has_value(boot_invariant):
            boot_name = lookup(management["boot_regions"], 0)
            boot_region_index = (
                _found
                if (
                    _found := next(
                        (
                            pos
                            for (pos, region) in enumerate(regions)
                            if region["name"] == boot_name
                        ),
                        None,
                    )
                )
                is not None
                else fail_emit(
                    f"management boot region {stringify(boot_name)} is absent from the typed region plan"
                )
            )
        else:
            boot_region_index = 0
        target_id = runtime_region["target"]
        target_index = next(
            (pos for (pos, plan) in enumerate(target_plans) if plan["id"] == target_id), None
        )
        runtime_target_plan = target_plans[target_index]
        runtime_target_protocol = stringify(targets[target_id]["protocol"])
        if performance_runtime and runtime_target_protocol != "axi4":
            fail_emit(f"{stringify(runtime_mode)} runtime requires an AXI target region")
        if performance_runtime and "axi_target_cdc" in runtime_target_plan["target_adapters"]:
            runtime_target_clock = "runtime_target_clk"
        else:
            runtime_target_clock = "clk"
        address = runtime_region["start"]
        runtime_data = 0x7479706564000001 & ((1 << fabric["data_width"]) - 1)
        endpoint_width = integer(targets[target_id]["data_width"], "runtime target data width")
        if runtime_target_protocol != "axi4" and endpoint_width < fabric["data_width"]:
            # A narrow register returns the same pattern in each fabric lane.
            lane = runtime_data & ((1 << endpoint_width) - 1)
            runtime_data = 0
            for offset in range(0, fabric["data_width"], endpoint_width):
                runtime_data |= lane << offset
        if has_value(management.get("enabled", False)):

            def render_unauthorized_ahb(plan):
                endpoint = masters[plan["id"]]
                return (
                    stringify(endpoint["protocol"]) == "ahb_lite"
                    and endpoint["name"] not in management["authorized_masters"]
                )

            unauthorized_ahb = next(
                (plan for plan in master_plans if render_unauthorized_ahb(plan)), None
            )
        else:
            unauthorized_ahb = None
        runtime_declarations = "  logic runtime_done, runtime_error;"
        if has_value(performance_runtime):
            runtime_declarations = (
                runtime_declarations
                + """
logic [7:0] runtime_target_last_aw_len, runtime_target_last_ar_len;
logic [31:0] runtime_target_write_bursts, runtime_target_read_bursts;
logic [31:0] runtime_target_write_beats, runtime_target_read_beats;
"""
            )
        if has_value(outstanding_runtime):
            if has_value(management.get("enabled", False)):
                fail_emit(
                    f"{stringify(runtime_mode)} runtime is incompatible with management bootstrap"
                )
            master_performance = masters[master_id]["resolved_performance"]
            if runtime_mode == "outstanding_write":
                capacity_key = "max_write_outstanding"
            else:
                capacity_key = "max_read_outstanding"
            if runtime_mode == "outstanding_write":
                capacity_name = "write"
            else:
                capacity_name = "read"
            if runtime_window > master_performance[capacity_key]:
                fail_emit(
                    f"runtime window {stringify(runtime_window)} exceeds master {stringify(master_id)} {stringify(capacity_name)} capacity"
                )
            if runtime_window > 1 << integer(
                masters[master_id]["id_width"], "runtime master ID width"
            ):
                fail_emit(
                    f"runtime window {stringify(runtime_window)} exceeds master {stringify(master_id)} ID capacity"
                )
            master_capabilities = runtime_master["capabilities"]
            target_capabilities = runtime_target_plan["capabilities"]
            if runtime_burst_length > integer(
                master_capabilities["max_burst_length"],
                f"master {stringify(master_id)} max burst length",
            ):
                fail_emit(
                    f"runtime burst length {stringify(runtime_burst_length)} exceeds master {stringify(master_id)} capability"
                )
            if runtime_burst_length > integer(
                target_capabilities["max_burst_length"],
                f"target {stringify(target_id)} max burst length",
            ):
                fail_emit(
                    f"runtime burst length {stringify(runtime_burst_length)} exceeds target {stringify(target_id)} capability"
                )
            if runtime_burst_length > 1 and (
                "incr" not in master_capabilities["burst_types"]
                or "incr" not in target_capabilities["burst_types"]
            ):
                fail_emit(
                    f"runtime multi-beat INCR burst is unsupported on {stringify(master_id)}->{stringify(target_id)}"
                )
            runtime_declarations = (
                runtime_declarations
                + """
logic [63:0] runtime_average_latency;
logic [31:0] runtime_p99_latency, runtime_max_latency, runtime_max_outstanding;
"""
            )
            if runtime_mode == "outstanding_write":
                runtime_declarations = (
                    runtime_declarations + "  logic [31:0] runtime_max_aw_ahead;\n"
                )
                runtime_master_module = "ocn_tb_axi_write_outstanding_master"
            else:
                runtime_master_module = "ocn_tb_axi_read_outstanding_master"
            runtime_master_watchdog = min(
                [
                    max(
                        [
                            10000000,
                            runtime_iterations
                            * runtime_burst_length
                            * (runtime_target_stall + 64)
                            * 10,
                        ]
                    ),
                    4294967295,
                ]
            )
            runtime_master_parameters = chomp(
                f""".AddrWidth(32), .DataWidth({fabric["data_width"]}), .IdWidth({stringify(fabric["local_id_width"])}),
.BaseAddress(32'h{stringify("%08x" % (address,))}), .Iterations({stringify(runtime_iterations)}),
.Window({stringify(runtime_window)}), .BurstLength({stringify(runtime_burst_length)}),
.ResponseBackpressurePeriod({stringify(runtime_response_backpressure)}),
{stringify(f".AwWGapCycles({stringify(runtime_aw_w_gap)})," if runtime_mode == "outstanding_write" else "")}
{stringify(f".ResponseBackpressureCycles({stringify(runtime_response_backpressure_cycles)})," if runtime_mode == "outstanding_write" else "")}
.WatchdogCycles({stringify(runtime_master_watchdog)})
"""
            )
        elif has_value(protocol_runtime):
            runtime_master_module = "ocn_tb_axi_write_protocol_master"
            runtime_master_parameters = chomp(
                f""".AddrWidth(32), .DataWidth({fabric["data_width"]}), .IdWidth({stringify(fabric["local_id_width"])}),
.GoodAddress(32'h{stringify("%08x" % (address,))}),
.ErrorAddress(32'h{stringify("%08x" % (address + 256,))}), .DeniedAddress(32'hf0000000)
"""
            )
        else:
            if has_value(management.get("enabled", False)):
                runtime_master_module = "ocn_tb_axi_runtime_config_master"
            else:
                runtime_master_module = "ocn_tb_axi_smoke_master"
            if has_value(management.get("enabled", False)):
                runtime_master_parameters = chomp(
                    f""".AddrWidth(32), .DataWidth({fabric["data_width"]}), .IdWidth({stringify(fabric["local_id_width"])}),
.NumRegions({len(regions)}), .MasterIndex({stringify(master_index)}),
.TestBootInvariant(1'b{stringify(1 if has_value(boot_invariant) else 0)}), .BootRegionIndex({stringify(boot_region_index)}),
.ExternalBoundaryAfterEnable(1'b{stringify(0 if has_value(boot_invariant) else 1)}),
.ManagementBase(32'h{stringify("%08x" % (management["base_address"],))}),
.ManagementSize({stringify(management["size_bytes"])}),
.DataAddress(32'h{stringify("%08x" % (address,))}), .Iterations({stringify(runtime_iterations)}),
.DataValue({fabric["data_width"]}'h{stringify(f"%0{stringify(fabric['data_width'] // 4)}x" % (runtime_data,))})
"""
                )
            else:
                runtime_master_parameters = chomp(
                    f""".AddrWidth(32), .DataWidth({fabric["data_width"]}), .IdWidth({stringify(fabric["local_id_width"])}),
.AllowedAddr(32'h{stringify("%08x" % (address,))}), .DeniedAddr('0), .TestDenied(1'b0),
.Iterations({stringify(runtime_iterations)}),
.DataValue({fabric["data_width"]}'h{stringify(f"%0{stringify(fabric['data_width'] // 4)}x" % (runtime_data,))})
"""
                )
        if has_value(outstanding_runtime):
            runtime_metric_ports = chomp(
                f""".average_latency_cycles_o(runtime_average_latency),
.p99_latency_cycles_o(runtime_p99_latency),
.max_latency_cycles_o(runtime_max_latency),
.max_outstanding_o(runtime_max_outstanding),
{stringify(".max_aw_ahead_o(runtime_max_aw_ahead)," if runtime_mode == "outstanding_write" else "")}
"""
            )
        else:
            runtime_metric_ports = ""
        if has_value(protocol_runtime):
            runtime_target_error_ports = chomp(
                f""".error_enable_i(1'b1),
.error_address_i(32'h{stringify("%08x" % (address + 256,))}),
.error_address_mask_i(32'hffff_ffff),
"""
            )
        else:
            runtime_target_error_ports = ".error_enable_i(1'b0),\n      .error_address_i('0),\n      .error_address_mask_i('0),"
        if has_value(performance_runtime):
            runtime_target_instance = chomp(
                f"""ocn_tb_axi_burst_memory #(
  .MemWords(65536), .StallCycles({stringify(runtime_target_stall)}), .ErrorAddressMask('0)
) i_runtime_target (
  .clk_i({stringify(runtime_target_clock)}), .rst_ni({stringify(fabric_reset)}), .axi(target_{stringify(target_id)}_endpoint),
  .last_aw_len_o(runtime_target_last_aw_len),
  .last_ar_len_o(runtime_target_last_ar_len),
  .last_aw_cache_o(), .last_aw_prot_o(),
  .last_ar_cache_o(), .last_ar_prot_o(),
  .write_burst_count_o(runtime_target_write_bursts),
  .write_beat_count_o(runtime_target_write_beats),
  .read_burst_count_o(runtime_target_read_bursts),
  .read_beat_count_o(runtime_target_read_beats), {stringify(runtime_target_error_ports)}
  .stall_override_enable_i(1'b0),
  .stall_cycles_i('0), .wait_enable_i(1'b0), .wait_address_i('0),
  .wait_address_mask_i('0), .wait_cycles_i('0), .b_delay_enable_i(1'b0),
  .b_delay_cycles_i('0), .force_b_id_enable_i(1'b0), .force_b_id_i('0),
  .force_r_last_enable_i(1'b0), .force_r_last_value_i(1'b0),
  .force_r_id_enable_i(1'b0), .force_r_id_i('0), .random_wait_enable_i(1'b0),
  .random_wait_seed_i(32'h1), .random_wait_mode_i('0), .rlast_fault_mode_i('0));
"""
            )
        elif runtime_target_protocol == "axi4":
            runtime_target_instance = chomp(
                f"""ocn_tb_axi_smoke_memory i_runtime_target (
  .clk_i({stringify(runtime_target_clock)}), .rst_ni({stringify(fabric_reset)}), .axi(target_{stringify(target_id)}_endpoint));
"""
            )
        elif runtime_target_protocol in ["apb3", "apb4"]:
            island = island_by_target.get(target_id)
            if runtime_target_protocol == "apb3":
                responder = "ocn_platform_apb3_reg_target"
            else:
                responder = "ocn_platform_apb4_reg_target"
            if island is None:
                runtime_target_instance = chomp(
                    f"""{responder} #(.ReadyDelay(1)) i_runtime_target (
  .clk_i({runtime_target_clock}), .rst_ni({fabric_reset}),
  .apb(target_{target_id}_endpoint));
"""
                )
            else:
                runtime_target_instance = chomp(
                    f"""for (genvar runtime_apb_index = 0;
     runtime_apb_index < {len(island["peripherals"])};
     runtime_apb_index++) begin : gen_runtime_apb_target
  {stringify(responder)} #(.ReadyDelay(1)) i_runtime_target (
    .clk_i({stringify(runtime_target_clock)}), .rst_ni({stringify(fabric_reset)}),
    .apb(target_{stringify(target_id)}_endpoint[runtime_apb_index]));
end
"""
                )
        elif runtime_target_protocol == "ahb_lite":
            runtime_target_instance = chomp(
                f"""ocn_platform_ahb_lite_reg_target i_runtime_target (
  .clk_i({stringify(runtime_target_clock)}), .rst_ni({stringify(fabric_reset)}),
  .ahb(target_{stringify(target_id)}_endpoint));
"""
            )
        else:
            runtime_target_instance = fail_emit(
                f"typed sequential runtime target protocol {stringify(runtime_target_protocol)} is unsupported"
            )
        runtime_instances = f"""{stringify(runtime_master_module)} #(
  {stringify(runtime_master_parameters)}
) i_runtime_master (
  .clk_i({stringify(runtime_clock)}), .rst_ni({stringify(runtime_reset)}), .axi(master_{stringify(master_id)}_endpoint),
  {stringify(runtime_metric_ports)}
  {stringify(".target_write_burst_count_i(runtime_target_write_bursts)," if has_value(protocol_runtime) else "")}
  .done_o(runtime_done), .error_o(runtime_error));
{stringify(runtime_target_instance)}
"""
        if has_value(unauthorized_ahb):
            unauthorized_id = unauthorized_ahb["id"]
            runtime_declarations = (
                runtime_declarations + "\n  logic unauthorized_done, unauthorized_error;"
            )
            runtime_instances = (
                runtime_instances
                + f"""ocn_tb_ahb_lite_smoke_master #(
  .DeniedAddr(32'h{stringify("%08x" % (management["base_address"],))}),
  .OnlyDenied(1'b1), .Iterations(1)
) i_unauthorized_management_master (
  .clk_i(clk), .rst_ni({stringify(fabric_reset)}), .ahb(master_{stringify(unauthorized_id)}_endpoint),
  .done_o(unauthorized_done), .error_o(unauthorized_error));
"""
            )
        if has_value(unauthorized_ahb):
            runtime_wait = "wait (runtime_done && unauthorized_done);"
        else:
            runtime_wait = "wait (runtime_done);"
        if has_value(unauthorized_ahb):
            unauthorized_check = 'if (unauthorized_error) $fatal(1, "unauthorized management access did not return AHB ERROR");'
        else:
            unauthorized_check = ""
        if runtime_mode == "outstanding_read":
            performance_marker = chomp(
                f"""$display("SOCGEN_TYPED_CHAIN_PERFORMANCE_METRICS target={stringify(target_id)} transactions={stringify(runtime_iterations)} window={stringify(runtime_window)} queue_depth={stringify(targets[target_id]["resolved_performance"]["queue_depth"])} slices={stringify(targets[target_id]["resolved_performance"]["register_slices"])} ingress_cdc_log_depth={stringify(masters[master_id]["resolved_performance"]["cdc_log_depth"])} target_cdc_log_depth={stringify(targets[target_id]["resolved_performance"]["cdc_log_depth"])} target_stall={stringify(runtime_target_stall)} avg_cycles=%0d p99_cycles=%0d max_cycles=%0d max_outstanding=%0d ingress_cdc_hwm=%0d target_cdc_hwm=%0d queue_hwm=%0d burst_length={stringify(runtime_burst_length)} target_bursts=%0d target_beats=%0d last_len=%0d",
         runtime_average_latency, runtime_p99_latency, runtime_max_latency,
         runtime_max_outstanding, master_cdc_high_water[{stringify(master_index)}],
         target_cdc_high_water[{stringify(target_index)}], target_queue_high_water[{stringify(target_index)}],
         runtime_target_read_bursts, runtime_target_read_beats,
         runtime_target_last_ar_len);
"""
            )
        elif runtime_mode == "outstanding_write":
            performance_marker = chomp(
                f"""$display("SOCGEN_TYPED_CHAIN_WRITE_PERFORMANCE_METRICS target={stringify(target_id)} transactions={stringify(runtime_iterations)} window={stringify(runtime_window)} aw_w_gap={stringify(runtime_aw_w_gap)} b_backpressure={stringify(runtime_response_backpressure_cycles)} queue_depth={stringify(targets[target_id]["resolved_performance"]["queue_depth"])} slices={stringify(targets[target_id]["resolved_performance"]["register_slices"])} ingress_cdc_log_depth={stringify(masters[master_id]["resolved_performance"]["cdc_log_depth"])} target_stall={stringify(runtime_target_stall)} avg_cycles=%0d p99_cycles=%0d max_cycles=%0d max_outstanding=%0d max_aw_ahead=%0d ingress_cdc_hwm=%0d target_cdc_hwm=%0d queue_hwm=%0d burst_length={stringify(runtime_burst_length)} target_bursts=%0d target_beats=%0d last_len=%0d",
         runtime_average_latency, runtime_p99_latency, runtime_max_latency,
         runtime_max_outstanding, runtime_max_aw_ahead,
         master_cdc_high_water[{stringify(master_index)}],
         target_cdc_high_water[{stringify(target_index)}], target_queue_high_water[{stringify(target_index)}],
         runtime_target_write_bursts, runtime_target_write_beats,
         runtime_target_last_aw_len);
"""
            )
        elif has_value(protocol_runtime):
            performance_marker = f'$display("SOCGEN_TYPED_CHAIN_WRITE_PROTOCOL_PASS target={stringify(target_id)} sanitizer=1 target_writes=%0d target_beats=%0d", runtime_target_write_bursts, runtime_target_write_beats);'
        else:
            performance_marker = ""
        runtime_completion = f"""{stringify(runtime_wait)}
repeat (8) @(posedge clk);
if (runtime_error) $fatal(1, "typed generated composition runtime scoreboard failed");
{stringify(unauthorized_check)}
{stringify(performance_marker)}
{stringify('$display("SOCGEN_MANAGEMENT_CDC_POR_PASS fabric_half=%0d management_half=%0d phase=%0d por_mode=%0d skew=%0d", fabric_half_period_ns, management_half_period_ns, management_phase_ns, por_mode, por_skew_cycles);' if has_value(management_async_runtime) else "")}
$display("SOCGEN_TYPED_CHAIN_RUNTIME_PASS master={stringify(master_id)} target={stringify(target_id)} address=0x{stringify("%08x" % (address,))}");
$display("SOCGEN_TYPED_CHAIN_SMOKE_PASS masters={len(master_plans)} targets={len(target_plans)}");
$finish;
"""
    clock_reset_declarations, reset_sequence = clock_and_reset(management_runtime)
    return CHAIN_SMOKE.format(
        config=stringify(config_name),
        clock_reset="".join(
            map(stringify, [f"  {line}" for line in clock_reset_declarations.splitlines(True)])
        ),
        runtime_source_clock="  logic runtime_source_clk = 1'b0;\n  always #1 runtime_source_clk = ~runtime_source_clk;"
        if has_value(performance_runtime)
        else "",
        runtime_target_clock="  logic runtime_target_clk = 1'b0;\n  always #7 runtime_target_clk = ~runtime_target_clk;"
        if has_value(performance_target_cdc)
        else "",
        declarations="\n".join(map(stringify, declarations)),
        runtime_declarations=stringify(runtime_declarations),
        top_ports=",\n      ".join(map(stringify, top_ports)),
        runtime_instances=stringify(runtime_instances),
        reset_sequence="".join(
            map(stringify, [f"    {line}" for line in reset_sequence.splitlines(True)])
        ),
        completion=stringify(runtime_completion),
        watchdog_ns=stringify(runtime_watchdog_ns),
    )
