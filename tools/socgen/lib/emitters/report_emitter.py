from socgen.lib.support import csv_text, filtered, has_value, sorted_entries, stringify


def emit(resolved_ir):
    return {
        "address_map.csv": address_map(resolved_ir),
        "connectivity.csv": connectivity(resolved_ir),
        "performance_contract.csv": performance_contract(resolved_ir),
    }


def address_map(ir):
    _rows_1 = []
    csv = _rows_1
    csv.append(["index", "name", "target", "start", "end", "access"])
    for region in ir["regions"]:
        csv.append(
            [
                region["index"],
                region["name"],
                region["target"],
                "0x%08x" % (region["start"],),
                "0x%08x" % (region["end"],),
                "|".join(map(stringify, region["access"])),
            ]
        )
    return csv_text(_rows_1)


def connectivity(ir):
    _rows_2 = []
    csv = _rows_2
    csv.append(["master", "region", "target", "bridge_chain", "cdc_present", "cdc_required"])
    for path in ir["paths"]:
        csv.append(
            [
                path["master"],
                path["region"],
                path["target"],
                "|".join(map(stringify, path["bridges"])),
                1 if has_value(path["cdc"]) else 0,
                1 if has_value(path["cdc_required"]) else 0,
            ]
        )
    return csv_text(_rows_2)


RTL_MAPPINGS = {
    "fabric.ingress_cdc_log_depth": "ocn_multiclock_xbar.CdcLogDepth",
    "fabric.target_cdc_log_depth": "target_chain.axi_target_cdc.LogDepth",
    "fabric.ingress_cdc_sync_stages": "ocn_multiclock_xbar.CdcSyncStages",
    "fabric.target_cdc_sync_stages": "target_chain.axi_target_cdc.SyncStages",
    "fabric.max_master_transactions": "ocn_multiclock_xbar.MaxMasterTransactions",
    "fabric.max_target_transactions": "ocn_multiclock_xbar.MaxTargetTransactions",
    "fabric.target_queue_depth": "target_chain.axi_transaction_fifo.Depth",
    "fabric.register_slices": "typed_chain.axi_register_slice.count",
    "master.cdc_log_depth": "master_chain.axi_ingress_cdc.LogDepth",
    "master.cdc_sync_stages": "master_chain.axi_ingress_cdc.SyncStages",
    "master.posted_write_enable": "master_chain.ahb_lite_to_axi32.PostedWriteEnable",
    "master.write_sanitizer_enable": "master_chain.ocn_axi_write_sanitizer",
    "master.posted_write_depth": "master_chain.ahb_lite_to_axi32.PostedCommandDepth",
    "master.max_read_outstanding": "planner.capacity.max_read_outstanding",
    "master.max_write_outstanding": "planner.capacity.max_write_outstanding",
    "master.register_slices": "master_chain.axi_register_slice.count",
    "target.cdc_log_depth": "target_chain.axi_target_cdc.LogDepth",
    "target.cdc_sync_stages": "target_chain.axi_target_cdc.SyncStages_or_APB_fixed_2",
    "target.queue_depth": "target_chain.axi_transaction_fifo.Depth",
    "target.max_outstanding": "planner.capacity.max_outstanding",
    "target.register_slices": "target_chain.axi_register_slice.count",
    "target.post_limiter_register_slices": "target_chain.post_limiter_axi_register_slice.count",
    "target.b_response_slices": "target_chain.axi_b_response_slice.count",
    "target.latency_budget_cycles": "planner.constraint.latency_budget_cycles",
    "qos.enabled": "ocn_cfg_multiclock_xbar.EnableQos",
    "qos.policy": "qos_arbitration.policy",
    "qos.levels": "qos_arbitration.levels",
    "qos.aging_cycles": "qos_arbitration.aging_cycles",
    "qos.runtime_config": "ocn_cfg_registers.capability.qos_runtime",
    "qos_master.priority": "qos_source_cfg.priority",
    "qos_master.admission_enable": "qos_source_cfg.admission_enable",
    "qos_target.enabled": "qos_target_cfg.enable",
    "qos_target.grant_quantum": "qos_target_cfg.grant_quantum",
    "qos_target.aging_thresholds": "qos_aging_cfg.thresholds",
    "qos_target.max_promotions": "qos_aging_cfg.max_promotions",
}


def performance_contract(ir):
    performance = ir.get("performance", {})
    if ir["backend"] == "topology_only":
        mappings = {}
    else:
        mappings = RTL_MAPPINGS
    _rows_3 = []
    csv = _rows_3
    csv.append(["scope", "name", "field", "value", "resolved_ir_path", "rtl_mapping"])
    append_performance_rows(
        csv,
        mappings,
        "fabric",
        "fabric",
        performance.get("fabric", {}),
        "performance.fabric",
        "fabric",
    )
    for name, fields in sorted_entries(performance.get("masters", {})):
        append_performance_rows(
            csv, mappings, "master", name, fields, f"performance.masters.{name}", "master"
        )
    for name, fields in sorted_entries(performance.get("targets", {})):
        append_performance_rows(
            csv, mappings, "target", name, fields, f"performance.targets.{name}", "target"
        )
    qos = performance.get("qos", {})
    append_performance_rows(
        csv,
        mappings,
        "qos",
        "fabric",
        filtered(qos, lambda field, _: field not in ["masters", "targets"]),
        "performance.qos",
        "qos",
    )
    for name, fields in sorted_entries(qos.get("masters", {})):
        append_performance_rows(
            csv,
            mappings,
            "qos_master",
            name,
            fields,
            f"performance.qos.masters.{name}",
            "qos_master",
        )
    for name, fields in sorted_entries(qos.get("targets", {})):
        append_performance_rows(
            csv,
            mappings,
            "qos_target",
            name,
            fields,
            f"performance.qos.targets.{name}",
            "qos_target",
        )
    return csv_text(_rows_3)


def append_performance_rows(csv, mappings, scope, name, fields, path, mapping_scope):
    for field, value in sorted_entries(fields):
        csv.append(
            [
                scope,
                name,
                field,
                value,
                f"{path}.{field}",
                mappings.get(f"{stringify(mapping_scope)}.{field}", "unmapped"),
            ]
        )
    return sorted_entries(fields)
