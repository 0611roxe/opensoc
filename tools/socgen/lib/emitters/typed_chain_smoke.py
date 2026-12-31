"""Render the typed chain smoke test and its traffic, clocks and reset sequencing."""

from socgen.lib.emitters.typed_chain_common import axi_decl, fail_emit
from socgen.lib.emitters.typed_chain_runtime import SmokePlan, runtime_pattern
from socgen.lib.support import (
    chomp,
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


def clock_and_reset(management_runtime: bool) -> tuple[str, str]:
    if management_runtime:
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
    if management_runtime:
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


def endpoint_wiring(model: SmokePlan) -> tuple[list[str], list[str]]:
    master_plans, target_plans = model.master_plans, model.target_plans
    fabric_reset = model.fabric_reset
    declarations = []
    top_ports = [
        ".fabric_clk_i(clk)",
        f".fabric_rst_ni({fabric_reset})",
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
    declarations.append(f"  logic [{len(master_plans) - 1}:0][31:0] master_cdc_high_water;")
    declarations.append(f"  logic [{len(target_plans) - 1}:0][31:0] target_cdc_high_water;")
    declarations.append(f"  logic [{len(target_plans) - 1}:0][31:0] target_queue_high_water;")
    for plan in master_plans:
        id_ = plan["id"]
        endpoint = model.masters[id_]
        protocol = endpoint["protocol"]
        declarations.append(
            f"  OCN_AHB_LITE #(.ADDR_WIDTH(32), .DATA_WIDTH(32)) master_{id_}_endpoint ();"
            if protocol == "ahb_lite"
            else axi_decl(f"master_{id_}_endpoint", endpoint["data_width"], endpoint["id_width"])
        )
        endpoint_clock, endpoint_reset = model.master_domain(plan)
        top_ports.extend(
            [
                f".master_{id_}_clk_i({endpoint_clock})",
                f".master_{id_}_rst_ni({endpoint_reset})",
                f".master_{id_}(master_{id_}_endpoint)",
            ]
        )
    for plan in target_plans:
        id_ = plan["id"]
        endpoint = model.targets[id_]
        protocol = endpoint["protocol"]
        island = model.island_by_target.get(id_)
        if island is not None:
            endpoint_suffix = f" [{len(island['peripherals']) - 1}:0]"
        else:
            endpoint_suffix = ""
        if protocol == "axi4":
            declarations.append(
                axi_decl(
                    f"target_{id_}_endpoint",
                    endpoint["data_width"],
                    endpoint.get("id_width", 0),
                )
            )
        elif protocol == "ahb_lite":
            declarations.append(
                f"  OCN_AHB_LITE #(.ADDR_WIDTH(32), .DATA_WIDTH(32)) target_{id_}_endpoint ();"
            )
        elif protocol == "apb3":
            declarations.append(
                f"  OCN_APB3 #(.ADDR_WIDTH(32), .DATA_WIDTH(32)) target_{id_}_endpoint{endpoint_suffix} ();"
            )
        elif protocol == "apb4":
            declarations.append(
                f"  APB #(.ADDR_WIDTH(32), .DATA_WIDTH(32)) target_{id_}_endpoint{endpoint_suffix} ();"
            )
        endpoint_clock = model.target_clock(plan)
        top_ports.extend(
            [
                f".target_{id_}_clk_i({endpoint_clock})",
                f".target_{id_}_rst_ni({fabric_reset})",
                f".target_{id_}(target_{id_}_endpoint)",
            ]
        )
    return declarations, top_ports


def master_driver(
    model: SmokePlan, master_index: int, address: int, target_id: str
) -> tuple[str, str, str, str]:
    fabric, management = model.fabric, model.management
    traffic = model.traffic
    master_id = model.master_plans[master_index]["id"]
    id_width = model.masters[master_id]["id_width"]
    runtime_data = runtime_pattern(fabric["data_width"], model.targets[target_id])
    data_hex = format(runtime_data, f"0{fabric['data_width'] // 4}x")
    boot = model.boot_index()
    runtime_declarations = "  logic runtime_done, runtime_error;"
    if traffic.performance:
        runtime_declarations = (
            runtime_declarations
            + """
logic [7:0] runtime_target_last_aw_len, runtime_target_last_ar_len;
logic [31:0] runtime_target_write_bursts, runtime_target_read_bursts;
logic [31:0] runtime_target_write_beats, runtime_target_read_beats;
"""
        )
    if traffic.outstanding:
        runtime_declarations = (
            runtime_declarations
            + """
logic [63:0] runtime_average_latency;
logic [31:0] runtime_p99_latency, runtime_max_latency, runtime_max_outstanding;
"""
        )
        if traffic.mode == "outstanding_write":
            runtime_declarations = runtime_declarations + "  logic [31:0] runtime_max_aw_ahead;\n"
            runtime_master_module = "ocn_tb_axi_write_outstanding_master"
        else:
            runtime_master_module = "ocn_tb_axi_read_outstanding_master"
        runtime_master_parameters = chomp(
            f""".AddrWidth(32), .DataWidth({fabric["data_width"]}), .IdWidth({id_width}),
.BaseAddress(32'h{address:08x}), .Iterations({traffic.iterations}),
.Window({traffic.window}), .BurstLength({traffic.burst_length}),
.ResponseBackpressurePeriod({traffic.backpressure}),
{(f".AwWGapCycles({traffic.aw_w_gap})," if traffic.mode == "outstanding_write" else "")}
{(f".ResponseBackpressureCycles({traffic.backpressure_cycles})," if traffic.mode == "outstanding_write" else "")}
.WatchdogCycles({traffic.watchdog_cycles})
"""
        )
    elif traffic.mode == "write_protocol":
        runtime_master_module = "ocn_tb_axi_write_protocol_master"
        runtime_master_parameters = chomp(
            f""".AddrWidth(32), .DataWidth({fabric["data_width"]}), .IdWidth({id_width}),
.GoodAddress(32'h{address:08x}),
.ErrorAddress(32'h{address + 256:08x}), .DeniedAddress(32'hf0000000)
"""
        )
    else:
        if model.managed:
            runtime_master_module = "ocn_tb_axi_runtime_config_master"
        else:
            runtime_master_module = "ocn_tb_axi_smoke_master"
        if model.managed:
            runtime_master_parameters = chomp(
                f""".AddrWidth(32), .DataWidth({fabric["data_width"]}), .IdWidth({id_width}),
.NumRegions({len(model.regions)}), .MasterIndex({master_index}),
.TestBootInvariant(1'b{(1 if boot is not None else 0)}), .BootRegionIndex({boot or 0}),
.ExternalBoundaryAfterEnable(1'b{(0 if boot is not None else 1)}),
.ManagementBase(32'h{management["base_address"]:08x}),
.ManagementSize({management["size_bytes"]}),
.DataAddress(32'h{address:08x}), .Iterations({traffic.iterations}),
.DataValue({fabric["data_width"]}'h{data_hex})
"""
            )
        else:
            runtime_master_parameters = chomp(
                f""".AddrWidth(32), .DataWidth({fabric["data_width"]}), .IdWidth({id_width}),
.AllowedAddr(32'h{address:08x}), .DeniedAddr('0), .TestDenied(1'b0),
.Iterations({traffic.iterations}),
.DataValue({fabric["data_width"]}'h{data_hex})
"""
            )
    if traffic.outstanding:
        runtime_metric_ports = chomp(
            f""".average_latency_cycles_o(runtime_average_latency),
.p99_latency_cycles_o(runtime_p99_latency),
.max_latency_cycles_o(runtime_max_latency),
.max_outstanding_o(runtime_max_outstanding),
{(".max_aw_ahead_o(runtime_max_aw_ahead)," if traffic.mode == "outstanding_write" else "")}
"""
        )
    else:
        runtime_metric_ports = ""
    return (
        runtime_master_module,
        runtime_master_parameters,
        runtime_metric_ports,
        runtime_declarations,
    )


def target_responder(model: SmokePlan, target: dict, address: int) -> str:
    traffic = model.traffic
    fabric_reset = model.fabric_reset
    target_id = target["id"]
    runtime_target_protocol = model.targets[target_id]["protocol"]
    runtime_target_clock = model.target_clock(target)
    if traffic.mode == "write_protocol":
        runtime_target_error_ports = chomp(
            f""".error_enable_i(1'b1),
.error_address_i(32'h{address + 256:08x}),
.error_address_mask_i(32'hffff_ffff),
"""
        )
    else:
        runtime_target_error_ports = (
            ".error_enable_i(1'b0),\n      .error_address_i('0),\n      .error_address_mask_i('0),"
        )
    if traffic.performance:
        runtime_target_instance = chomp(
            f"""ocn_tb_axi_burst_memory #(
  .MemWords(65536), .StallCycles({traffic.stall}), .ErrorAddressMask('0)
) i_runtime_target (
  .clk_i({runtime_target_clock}), .rst_ni({fabric_reset}), .axi(target_{target_id}_endpoint),
  .last_aw_len_o(runtime_target_last_aw_len),
  .last_ar_len_o(runtime_target_last_ar_len),
  .last_aw_cache_o(), .last_aw_prot_o(),
  .last_ar_cache_o(), .last_ar_prot_o(),
  .write_burst_count_o(runtime_target_write_bursts),
  .write_beat_count_o(runtime_target_write_beats),
  .read_burst_count_o(runtime_target_read_bursts),
  .read_beat_count_o(runtime_target_read_beats), {runtime_target_error_ports}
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
  .clk_i({runtime_target_clock}), .rst_ni({fabric_reset}), .axi(target_{target_id}_endpoint));
"""
        )
    elif runtime_target_protocol in ["apb3", "apb4"]:
        island = model.island_by_target.get(target_id)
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
  {responder} #(.ReadyDelay(1)) i_runtime_target (
    .clk_i({runtime_target_clock}), .rst_ni({fabric_reset}),
    .apb(target_{target_id}_endpoint[runtime_apb_index]));
end
"""
            )
    elif runtime_target_protocol == "ahb_lite":
        runtime_target_instance = chomp(
            f"""ocn_platform_ahb_lite_reg_target i_runtime_target (
  .clk_i({runtime_target_clock}), .rst_ni({fabric_reset}),
  .ahb(target_{target_id}_endpoint));
"""
        )
    else:
        runtime_target_instance = fail_emit(
            f"typed sequential runtime target protocol {runtime_target_protocol} is unsupported"
        )
    return runtime_target_instance


def performance_message(
    model: SmokePlan, target_id: str, master_index: int, target_index: int
) -> str:
    traffic = model.traffic
    master_id = model.master_plans[master_index]["id"]
    masters, targets = model.masters, model.targets
    if traffic.mode == "outstanding_read":
        performance_marker = chomp(
            f"""$display("SOCGEN_TYPED_CHAIN_PERFORMANCE_METRICS target={target_id} transactions={traffic.iterations} window={traffic.window} queue_depth={targets[target_id]["resolved_performance"]["queue_depth"]} slices={targets[target_id]["resolved_performance"]["register_slices"]} ingress_cdc_log_depth={masters[master_id]["resolved_performance"]["cdc_log_depth"]} target_cdc_log_depth={targets[target_id]["resolved_performance"]["cdc_log_depth"]} target_stall={traffic.stall} avg_cycles=%0d p99_cycles=%0d max_cycles=%0d max_outstanding=%0d ingress_cdc_hwm=%0d target_cdc_hwm=%0d queue_hwm=%0d burst_length={traffic.burst_length} target_bursts=%0d target_beats=%0d last_len=%0d",
         runtime_average_latency, runtime_p99_latency, runtime_max_latency,
         runtime_max_outstanding, master_cdc_high_water[{master_index}],
         target_cdc_high_water[{target_index}], target_queue_high_water[{target_index}],
         runtime_target_read_bursts, runtime_target_read_beats,
         runtime_target_last_ar_len);
"""
        )
    elif traffic.mode == "outstanding_write":
        performance_marker = chomp(
            f"""$display("SOCGEN_TYPED_CHAIN_WRITE_PERFORMANCE_METRICS target={target_id} transactions={traffic.iterations} window={traffic.window} aw_w_gap={traffic.aw_w_gap} b_backpressure={traffic.backpressure_cycles} queue_depth={targets[target_id]["resolved_performance"]["queue_depth"]} slices={targets[target_id]["resolved_performance"]["register_slices"]} ingress_cdc_log_depth={masters[master_id]["resolved_performance"]["cdc_log_depth"]} target_stall={traffic.stall} avg_cycles=%0d p99_cycles=%0d max_cycles=%0d max_outstanding=%0d max_aw_ahead=%0d ingress_cdc_hwm=%0d target_cdc_hwm=%0d queue_hwm=%0d burst_length={traffic.burst_length} target_bursts=%0d target_beats=%0d last_len=%0d",
         runtime_average_latency, runtime_p99_latency, runtime_max_latency,
         runtime_max_outstanding, runtime_max_aw_ahead,
         master_cdc_high_water[{master_index}],
         target_cdc_high_water[{target_index}], target_queue_high_water[{target_index}],
         runtime_target_write_bursts, runtime_target_write_beats,
         runtime_target_last_aw_len);
"""
        )
    elif traffic.mode == "write_protocol":
        performance_marker = f'$display("SOCGEN_TYPED_CHAIN_WRITE_PROTOCOL_PASS target={target_id} sanitizer=1 target_writes=%0d target_beats=%0d", runtime_target_write_bursts, runtime_target_write_beats);'
    else:
        performance_marker = ""
    return performance_marker


def runtime_test(model: SmokePlan) -> tuple[str, str, str]:
    master_index, master = model.select_master()
    master_id = master["id"]
    region = model.select_region(master_id)
    target_id = region["target"]
    address = region["start"]
    target_index = next(
        (i for i, plan in enumerate(model.target_plans) if plan["id"] == target_id), None
    )
    if target_index is None:
        fail_emit(f"typed runtime target {target_id} has no plan")
    target = model.target_plans[target_index]
    model.validate_traffic(master, target)
    traffic = model.traffic
    runtime_clock, runtime_reset = model.master_domain(master)
    runtime_master_module, runtime_master_parameters, runtime_metric_ports, runtime_declarations = (
        master_driver(model, master_index, address, target_id)
    )
    runtime_target_instance = target_responder(model, target, address)
    management = model.management
    fabric_reset = model.fabric_reset
    unauthorized_ahb = next(
        (
            plan
            for plan in model.master_plans
            if model.masters[plan["id"]]["protocol"] == "ahb_lite"
            and not model.authorized(model.masters[plan["id"]]["name"])
        ),
        None,
    )
    runtime_instances = f"""{runtime_master_module} #(
  {runtime_master_parameters}
) i_runtime_master (
  .clk_i({runtime_clock}), .rst_ni({runtime_reset}), .axi(master_{master_id}_endpoint),
  {runtime_metric_ports}
  {(".target_write_burst_count_i(runtime_target_write_bursts)," if traffic.mode == "write_protocol" else "")}
  .done_o(runtime_done), .error_o(runtime_error));
{runtime_target_instance}
"""
    if unauthorized_ahb is not None:
        unauthorized_id = unauthorized_ahb["id"]
        runtime_declarations = (
            runtime_declarations + "\n  logic unauthorized_done, unauthorized_error;"
        )
        runtime_instances = (
            runtime_instances
            + f"""ocn_tb_ahb_lite_smoke_master #(
  .DeniedAddr(32'h{management["base_address"]:08x}),
  .OnlyDenied(1'b1), .Iterations(1)
) i_unauthorized_management_master (
  .clk_i(clk), .rst_ni({fabric_reset}), .ahb(master_{unauthorized_id}_endpoint),
  .done_o(unauthorized_done), .error_o(unauthorized_error));
"""
        )
        runtime_wait = "wait (runtime_done && unauthorized_done);"
        unauthorized_check = 'if (unauthorized_error) $fatal(1, "unauthorized management access did not return AHB ERROR");'
    else:
        runtime_wait = "wait (runtime_done);"
        unauthorized_check = ""
    performance_marker = performance_message(model, target_id, master_index, target_index)
    management_async_runtime = runtime_clock == "management_clk"
    runtime_completion = f"""{runtime_wait}
repeat (8) @(posedge clk);
if (runtime_error) $fatal(1, "typed generated composition runtime scoreboard failed");
{unauthorized_check}
{performance_marker}
{('$display("SOCGEN_MANAGEMENT_CDC_POR_PASS fabric_half=%0d management_half=%0d phase=%0d por_mode=%0d skew=%0d", fabric_half_period_ns, management_half_period_ns, management_phase_ns, por_mode, por_skew_cycles);' if management_async_runtime else "")}
$display("SOCGEN_TYPED_CHAIN_RUNTIME_PASS master={master_id} target={target_id} address=0x{address:08x}");
$display("SOCGEN_TYPED_CHAIN_SMOKE_PASS masters={len(model.master_plans)} targets={len(model.target_plans)}");
$finish;
"""
    return runtime_declarations, runtime_instances, runtime_completion


def emit_smoke(config_name: str, model: SmokePlan, runtime: bool) -> str:
    declarations, top_ports = endpoint_wiring(model)
    if runtime:
        runtime_declarations, runtime_instances, runtime_completion = runtime_test(model)
    else:
        runtime_declarations = runtime_instances = ""
        runtime_completion = f"""repeat (4) @(posedge clk);
$display("SOCGEN_TYPED_CHAIN_SMOKE_PASS masters={len(model.master_plans)} targets={len(model.target_plans)}");
$finish;
"""
    source_cdc = any(
        model.master_domain(plan)[0] == "runtime_source_clk" for plan in model.master_plans
    )
    target_cdc = any(
        model.target_clock(plan) == "runtime_target_clk" for plan in model.target_plans
    )
    clock_reset_declarations, reset_sequence = clock_and_reset(model.managed)
    return CHAIN_SMOKE.format(
        config=config_name,
        clock_reset="".join(f"  {line}" for line in clock_reset_declarations.splitlines(True)),
        runtime_source_clock="  logic runtime_source_clk = 1'b0;\n  always #1 runtime_source_clk = ~runtime_source_clk;"
        if source_cdc
        else "",
        runtime_target_clock="  logic runtime_target_clk = 1'b0;\n  always #7 runtime_target_clk = ~runtime_target_clk;"
        if target_cdc
        else "",
        declarations="\n".join(declarations),
        runtime_declarations=runtime_declarations,
        top_ports=",\n      ".join(top_ports),
        runtime_instances=runtime_instances,
        reset_sequence="".join(f"    {line}" for line in reset_sequence.splitlines(True)),
        completion=runtime_completion,
        watchdog_ns=model.traffic.watchdog_ns,
    )
