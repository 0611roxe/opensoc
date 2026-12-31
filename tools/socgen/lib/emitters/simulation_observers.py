"""Build the activity monitors and per-master checks used by the firmware testbench."""


def activity_signals(ports: list[dict], required: bool) -> dict[str, str]:
    active = [p["name"] for p in ports if p["name"].endswith("_master_active_o")]
    requests = [
        p["name"] for p in ports if p["name"].endswith(("_dma_tx_request_o", "_dma_rx_request_o"))
    ]
    declarations = []
    observers = []
    resets = []
    for prefix, names in (("activity", active), ("request", requests)):
        for name in names:
            cycles = f"{prefix}_cycles_{name}"
            rises = f"{prefix}_rises_{name}"
            previous = f"{prefix}_previous_{name}"
            declarations.append(
                f"  int unsigned {cycles} = 0, {rises} = 0;\n  logic {previous} = 1'b0;"
            )
            observers.append(
                f"      if ({name}) {cycles} <= {cycles} + 1;\n"
                f"      if ({name} && !{previous}) {rises} <= {rises} + 1;\n"
                f"      {previous} <= {name};"
            )
            resets.extend(
                (f"      {cycles} <= 0;", f"      {rises} <= 0;", f"      {previous} <= 1'b0;")
            )
    request_rises = " + ".join(f"request_rises_{name}" for name in requests) or "0"
    failures = []
    if required:
        failures.extend(
            f"activity_cycles_{name} == 0 || activity_rises_{name} == 0" for name in active
        )
        if requests:
            failures.append(f"{request_rises} == 0")
    failures.append("memory_id_error_count != 0")
    return {
        "special_declarations": "\n".join(declarations),
        "special_observers": "\n".join(observers),
        "special_resets": "\n".join(resets),
        "active_cycles": " + ".join(f"activity_cycles_{name}" for name in active) or "0",
        "active_rises": " + ".join(f"activity_rises_{name}" for name in active) or "0",
        "request_rises": request_rises,
        "metric_failure": " || ".join(failures),
    }


def render_master_threshold_override(expectation: dict) -> list[str]:
    index = expectation["index"]
    checks = []
    if expectation["min_accepted"] > 0:
        checks.append(f"master_min_accepted[{index}] < {expectation['min_accepted']}")
    if expectation["min_completed"] > 0:
        checks.append(f"master_min_completed[{index}] < {expectation['min_completed']}")
    lines = [
        f"""void'($value$plusargs("SOCGEN_MIN_ACCEPTED_{index}=%d", master_min_accepted[{index}]));""",
        f"""void'($value$plusargs("SOCGEN_MIN_COMPLETED_{index}=%d", master_min_completed[{index}]));""",
    ]
    if checks:
        lines.append(
            f"""if ({" || ".join(checks)}) $fatal(1, "SOCGEN_PROJECT_BOOT_FAIL master threshold override cannot lower contract index={index}");"""
        )
    return lines


def render_master_report(expectation: dict) -> str:
    index = expectation["index"]
    name = expectation["name"]
    return f"""$display("SOCGEN_MASTER_OBSERVER name={name} index={index} required={(1 if expectation["required"] else 0)} accepted=%0d completed=%0d outstanding=%0d hwm=%0d command_stall=%0d response_stall=%0d wait_max=%0d service_gap=%0d response_errors=%0d decerr=%0d overflow=%0b", master_accepted_count[{index}], master_completed_count[{index}], master_outstanding[{index}], master_outstanding_hwm[{index}], master_command_stall_cycles[{index}], master_response_stall_cycles[{index}], master_command_wait_max[{index}], master_max_service_gap[{index}], master_response_error_count[{index}], decerr_count[{index}], master_overflow_status[{index}]);"""


def master_signals(expectations: list[dict]) -> dict[str, str]:
    def values(field: str, *, packed: bool = False) -> str:
        # SV packed vectors use the highest master index first.
        entries = reversed(expectations) if packed else expectations
        return ", ".join(str(entry[field]) for entry in entries)

    overrides = [line for entry in expectations for line in render_master_threshold_override(entry)]
    reports = [render_master_report(entry) for entry in expectations]
    return {
        "master_min_accepted": values("min_accepted"),
        "master_min_completed": values("min_completed"),
        "master_max_response_errors": values("max_response_errors", packed=True),
        "master_max_decerr": values("max_decerr", packed=True),
        "threshold_overrides": "\n".join(f"    {line}" for line in overrides),
        "success_reports": "\n".join(f"        {line}" for line in reports),
        "timeout_reports": "\n".join(f"      {line}" for line in reports),
    }
