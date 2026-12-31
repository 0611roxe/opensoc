import re

import socgen.lib.diagnostics as diagnostics
from socgen.lib.support import (
    dig,
    freeze,
    has_value,
    match_pattern,
    sorted_entries,
    stringify,
)

SCHEMA = 1


def build(ir):
    try:
        masters = sorted_entries(ir["masters"], key=lambda entry: entry["index"])
        targets = sorted_entries(ir["targets"], key=lambda entry: entry["index"])
        source_bits = max([len(masters) - 1, 0]).bit_length()
        local_width = dig(ir, "fabric", "local_id_width")
        required_width = local_width + source_bits
        actual_width = dig(ir, "fabric", "target_id_width")
        if actual_width < required_width:
            fail_budget(
                f"fabric target ID width {stringify(actual_width)} cannot preserve {stringify(required_width)} bits"
            )
        warnings = []

        def build_master_row(master):
            performance = master["performance"]
            requested = max(
                [performance["max_read_outstanding"], performance["max_write_outstanding"]]
            )
            capability = dig(master, "plan", "capabilities", "max_outstanding") or requested
            if not requested > 0:
                fail_budget(f"master {stringify(master.get('name'))} requests zero outstanding")
            if requested > capability:
                if has_value(dig(master, "plan", "capabilities", "enforce_requested_outstanding")):
                    fail_budget(
                        f"master {stringify(master.get('name'))} requests {stringify(requested)} outstanding above capability {stringify(capability)}"
                    )
                warnings.append(
                    {
                        "code": "SOCGEN-W430",
                        "path": f"master:{master['name']}",
                        "message": f"configured capacity {stringify(requested)} exceeds provider issue limit {stringify(capability)}",
                    }
                )
            return {
                "name": master["name"],
                "index": master["index"],
                "protocol": dig(master, "endpoint", "protocol"),
                "requested_outstanding": requested,
                "effective_outstanding": min([requested, capability]),
                "capability_limit": capability,
                "adapter_chain": master["adapter_chain"],
            }

        master_rows = [build_master_row(master) for master in masters]
        by_master = {entry["name"]: entry for entry in master_rows}

        def build_target_row(target):
            paths = [path for path in ir["paths"] if path["target"] == target["name"]]
            request = (
                max([by_master[path["master"]]["effective_outstanding"] for path in paths]) or 1
            )
            performance = target["performance"]
            adapters = target["adapter_chain"]
            protocol = dig(target, "endpoint", "protocol")
            capability = dig(target, "plan", "capabilities", "max_outstanding") or request
            configured_limit = performance.get("max_outstanding", capability)
            if not configured_limit > 0:
                fail_budget(f"target {stringify(target.get('name'))} configures zero outstanding")
            if configured_limit > capability:
                if has_value(dig(target, "plan", "capabilities", "enforce_configured_outstanding")):
                    fail_budget(
                        f"target {stringify(target.get('name'))} configures {stringify(configured_limit)} outstanding above capability {stringify(capability)}"
                    )
                warnings.append(
                    {
                        "code": "SOCGEN-W432",
                        "path": f"target:{target['name']}",
                        "message": f"configured capacity {stringify(configured_limit)} exceeds provider accept limit {stringify(capability)}",
                    }
                )
            serialization = protocol in ["apb3", "apb4", "ahb_lite"] or any(
                match_pattern(name, re.compile("to_(?:apb[34]|ahb_lite)")) for name in adapters
            )
            if serialization and dig(
                target, "plan", "capabilities", "requires_parallel_outstanding"
            ):
                fail_budget(
                    f"target {stringify(target.get('name'))} requires parallel outstanding behind a serializing bridge"
                )
            path_limit = min(
                [capability, configured_limit, 1 if has_value(serialization) else configured_limit]
            )
            cdc = any("cdc" in name for name in adapters)
            if has_value(cdc):
                cdc_depth = 1 << performance["cdc_log_depth"]
            else:
                cdc_depth = None
            min_cdc_depth = dig(target, "plan", "capabilities", "min_cdc_fifo_depth") or 1
            if cdc and cdc_depth < min_cdc_depth:
                fail_budget(
                    f"target {stringify(target.get('name'))} CDC FIFO depth {stringify(cdc_depth)} is below provider minimum {stringify(min_cdc_depth)}"
                )
            if has_value(cdc_depth):
                path_limit = min([path_limit, cdc_depth])
            if request > path_limit:
                warnings.append(
                    {
                        "code": "SOCGEN-W431",
                        "path": f"target:{target['name']}",
                        "message": f"requested outstanding {stringify(request)} exceeds structural path limit {stringify(path_limit)}",
                    }
                )
            burst_split = any("burst_splitter" in name for name in adapters)
            width_adapter = next((name for name in adapters if "width_" in name), None)
            slices = (
                performance.get("register_slices", 0)
                + performance.get("post_limiter_register_slices", 0)
                + performance.get("b_response_slices", 0)
            )
            penalty = (
                slices
                + (2 * performance["cdc_sync_stages"] + 1 if has_value(cdc) else 0)
                + (2 if has_value(serialization) else 0)
            )
            return {
                "name": target["name"],
                "index": target["index"],
                "protocol": protocol,
                "adapter_chain": adapters,
                "requested_outstanding": request,
                "path_limit": path_limit,
                "cdc": {
                    "enabled": cdc,
                    "command_fifo_depth": cdc_depth,
                    "response_fifo_depth": cdc_depth,
                    "estimated_penalty_cycles": 2 * performance["cdc_sync_stages"] + 1
                    if has_value(cdc)
                    else 0,
                },
                "bridge": {
                    "serialization": "single_outstanding" if has_value(serialization) else "none",
                    "max_burst_expansion": 256 if has_value(burst_split) else 1,
                    "width_conversion": width_adapter or "none",
                },
                "register_slices": slices,
                "estimated_min_latency_cycles": penalty,
                "latency_budget_cycles": performance.get("latency_budget_cycles", None),
            }

        target_rows = [build_target_row(target) for target in targets]
        return freeze(
            {
                "schema": SCHEMA,
                "config": ir["config"],
                "id": {
                    "local_width": local_width,
                    "source_bits": source_bits,
                    "target_width_required": required_width,
                    "target_width_actual": actual_width,
                },
                "masters": master_rows,
                "targets": target_rows,
                "warnings": sorted_entries(
                    warnings, key=lambda entry: [entry["code"], entry["path"]]
                ),
            }
        )
    except KeyError as error:
        return fail_budget(f"resolved IR lacks budget field {stringify(error.args[0])}")


def render_markdown(report):
    lines = [
        f"# Fabric Budget: {report['config']}",
        "",
        "| Item | Value |",
        "|---|---:|",
        f"| Local ID width | {stringify(dig(report, 'id', 'local_width'))} |",
        f"| Source bits | {stringify(dig(report, 'id', 'source_bits'))} |",
        f"| Required target ID width | {stringify(dig(report, 'id', 'target_width_required'))} |",
        f"| Actual target ID width | {stringify(dig(report, 'id', 'target_width_actual'))} |",
        "",
        "| Target | Protocol | Requested | Limit | CDC depth | Serialization | Penalty |",
        "|---|---|---:|---:|---:|---|---:|",
    ]
    for target in report["targets"]:
        depth = dig(target, "cdc", "command_fifo_depth") or "-"
        lines.append(
            f"| {stringify(target.get('name'))} | {stringify(target.get('protocol'))} | {stringify(target.get('requested_outstanding'))} | {stringify(target.get('path_limit'))} | {stringify(depth)} | {stringify(dig(target, 'bridge', 'serialization'))} | {stringify(target.get('estimated_min_latency_cycles'))} |"
        )
    lines.append("")
    lines.append(f"Warnings: {len(report['warnings'])}")
    for warning in report["warnings"]:
        lines.append(
            f"- `{stringify(warning.get('code'))}` {stringify(warning.get('path'))}: {stringify(warning.get('message'))}"
        )
    return "\n".join(map(stringify, lines)) + "\n"


def fail_budget(message):
    raise diagnostics.Error(
        message,
        code="SOCGEN-E431",
        context="fabric capacity budget",
        hint="increase ID/FIFO capacity, lower outstanding, or select a less serializing path",
    )
