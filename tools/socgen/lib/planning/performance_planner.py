from socgen.lib.support import (
    dig,
    enumerate_values,
    has_value,
    intersection,
    items,
    parse_int,
    stringify,
)


class Error(Exception):
    pass


def plan(canonical):
    try:
        fabric = canonical["fabric"]
        fabric_cfg = mapping(fabric.get("performance", {}), "fabric.performance")
        defaults = {
            "ingress_cdc_log_depth": bounded(
                fabric_cfg.get("ingress_cdc_log_depth", 2),
                1,
                4,
                "fabric.performance.ingress_cdc_log_depth",
            ),
            "target_cdc_log_depth": bounded(
                fabric_cfg.get("target_cdc_log_depth", 2),
                1,
                4,
                "fabric.performance.target_cdc_log_depth",
            ),
            "ingress_cdc_sync_stages": bounded(
                fabric_cfg.get("ingress_cdc_sync_stages", 2),
                2,
                4,
                "fabric.performance.ingress_cdc_sync_stages",
            ),
            "target_cdc_sync_stages": bounded(
                fabric_cfg.get("target_cdc_sync_stages", 2),
                2,
                4,
                "fabric.performance.target_cdc_sync_stages",
            ),
            "max_master_transactions": bounded(
                fabric_cfg.get("max_master_transactions", 8),
                1,
                32,
                "fabric.performance.max_master_transactions",
            ),
            "max_target_transactions": bounded(
                fabric_cfg.get("max_target_transactions", 4),
                1,
                32,
                "fabric.performance.max_target_transactions",
            ),
            "target_queue_depth": fifo_depth(
                fabric_cfg.get("target_queue_depth", 0), "fabric.performance.target_queue_depth"
            ),
            "register_slices": bounded(
                fabric_cfg.get("register_slices", 0), 0, 2, "fabric.performance.register_slices"
            ),
        }

        def build_master(master):
            name = master["name"]
            cfg = mapping(master.get("performance", {}), f"master {name}.performance")
            posted = cfg.get("posted_write_enable", False)
            write_sanitizer = cfg.get("write_sanitizer_enable", False)
            if not isinstance(posted, bool):
                reject_input(f"master {name}.performance.posted_write_enable must be boolean")
            if not isinstance(write_sanitizer, bool):
                reject_input(f"master {name}.performance.write_sanitizer_enable must be boolean")
            if posted and stringify(master["protocol"]) != "ahb_lite":
                reject_input(f"master {name} enables posted writes on non-AHB ingress")
            if write_sanitizer and stringify(master["protocol"]) != "axi4":
                reject_input(f"master {name} enables write sanitizer on non-AXI ingress")
            max_write_outstanding = bounded(
                cfg.get("max_write_outstanding", 4 if has_value(posted) else 1),
                1,
                32,
                f"master {name}.performance.max_write_outstanding",
            )
            if write_sanitizer and max_write_outstanding != 1:
                reject_input(f"master {name} write sanitizer requires max_write_outstanding=1")
            return [
                name,
                {
                    "cdc_log_depth": bounded(
                        cfg.get("cdc_log_depth", defaults.get("ingress_cdc_log_depth")),
                        1,
                        4,
                        f"master {name}.performance.cdc_log_depth",
                    ),
                    "cdc_sync_stages": bounded(
                        cfg.get("cdc_sync_stages", defaults.get("ingress_cdc_sync_stages")),
                        2,
                        4,
                        f"master {name}.performance.cdc_sync_stages",
                    ),
                    "posted_write_enable": posted,
                    "write_sanitizer_enable": write_sanitizer,
                    "posted_write_depth": fifo_depth(
                        cfg.get("posted_write_depth", 4),
                        f"master {name}.performance.posted_write_depth",
                        allow_zero=False,
                    ),
                    "max_read_outstanding": bounded(
                        cfg.get("max_read_outstanding", 1),
                        1,
                        32,
                        f"master {name}.performance.max_read_outstanding",
                    ),
                    "max_write_outstanding": max_write_outstanding,
                    "register_slices": bounded(
                        cfg.get("register_slices", defaults.get("register_slices")),
                        0,
                        2,
                        f"master {name}.performance.register_slices",
                    ),
                },
            ]

        masters = dict(build_master(master) for master in canonical["masters"])

        def build_target(name, target):
            cfg = mapping(target.get("performance", {}), f"target {name}.performance")
            endpoint_limit = (
                dig(target, "transaction", "max_outstanding")
                or dig(target, "capabilities", "max_outstanding")
                or 1
            )
            max_outstanding = bounded(
                cfg.get("max_outstanding", endpoint_limit),
                1,
                32,
                f"target {name}.performance.max_outstanding",
            )
            cdc_sync_stages = bounded(
                cfg.get("cdc_sync_stages", defaults.get("target_cdc_sync_stages")),
                2,
                4,
                f"target {name}.performance.cdc_sync_stages",
            )
            if (
                stringify(target["protocol"]) in ["apb3", "apb4", "ahb_lite"]
                and max_outstanding > 1
            ):
                reject_input(
                    f"target {name} protocol bridge supports only one active outstanding transaction"
                )
            if stringify(target["protocol"]) in ["apb3", "apb4"] and cdc_sync_stages != 2:
                reject_input(f"target {name} APB CDC provider has a fixed two-stage synchronizer")
            return [
                name,
                {
                    "cdc_log_depth": bounded(
                        cfg.get("cdc_log_depth", defaults.get("target_cdc_log_depth")),
                        1,
                        4,
                        f"target {name}.performance.cdc_log_depth",
                    ),
                    "cdc_sync_stages": cdc_sync_stages,
                    "queue_depth": fifo_depth(
                        cfg.get("queue_depth", defaults.get("target_queue_depth")),
                        f"target {name}.performance.queue_depth",
                    ),
                    "max_outstanding": max_outstanding,
                    "register_slices": bounded(
                        cfg.get("register_slices", defaults.get("register_slices")),
                        0,
                        2,
                        f"target {name}.performance.register_slices",
                    ),
                    "post_limiter_register_slices": bounded(
                        cfg.get("post_limiter_register_slices", 0),
                        0,
                        2,
                        f"target {name}.performance.post_limiter_register_slices",
                    ),
                    "b_response_slices": bounded(
                        cfg.get("b_response_slices", 0),
                        0,
                        2,
                        f"target {name}.performance.b_response_slices",
                    ),
                    "latency_budget_cycles": bounded(
                        cfg.get("latency_budget_cycles", 1000000),
                        1,
                        1000000,
                        f"target {name}.performance.latency_budget_cycles",
                    ),
                },
            ]

        targets = dict(build_target(name, target) for (name, target) in items(canonical["targets"]))
        features = canonical.get("features", {})
        qos = mapping(features.get("qos", {}), "features.qos")
        qos_enabled = qos.get("enabled", False) is True
        qos_levels = qos.get("levels", 4 if has_value(qos_enabled) else 0)
        qos_aging_cycles = qos.get("aging_cycles", 128 if has_value(qos_enabled) else 0)
        if not has_value(qos_enabled) and int(qos_levels or 0) == 0:
            qos_levels = 4
        if not has_value(qos_enabled) and int(qos_aging_cycles or 0) == 0:
            qos_aging_cycles = 128

        def build_qos_contract(master):
            name = master["name"]
            cfg = mapping(master.get("qos", {}), f"master {name}.qos")
            return [
                name,
                {
                    "priority": bounded(
                        cfg.get("priority", 0), 0, 3, f"master {name}.qos.priority"
                    ),
                    "admission_enable": cfg.get("admission_enable", True) is True,
                },
            ]

        def build_qos_contract_2(name, target):
            cfg = mapping(target.get("qos", {}), f"target {name}.qos")
            thresholds = cfg.get(
                "aging_thresholds",
                [qos_aging_cycles, qos_aging_cycles * 2, qos_aging_cycles * 3]
                if has_value(qos_enabled)
                else [0, 0, 0],
            )
            if not (isinstance(thresholds, list) and len(thresholds) == 3):
                reject_input(f"target {name}.qos.aging_thresholds must contain three entries")
            thresholds = [
                bounded(value, 0, 1023, f"target {name}.qos.aging_thresholds[{index}]")
                for (value, index) in enumerate_values(thresholds)
            ]
            return [
                name,
                {
                    "enabled": cfg.get("enabled", qos_enabled) is True,
                    "grant_quantum": bounded(
                        cfg.get("grant_quantum", 0), 0, 255, f"target {name}.qos.grant_quantum"
                    ),
                    "aging_thresholds": thresholds,
                    "max_promotions": bounded(
                        cfg.get("max_promotions", 3 if has_value(qos_enabled) else 0),
                        0,
                        3,
                        f"target {name}.qos.max_promotions",
                    ),
                },
            ]

        qos_contract = {
            "enabled": qos_enabled,
            "policy": stringify(qos.get("policy", "fixed_priority_rr_aging")),
            "levels": bounded(qos_levels, 1, 4, "features.qos.levels"),
            "aging_cycles": bounded(qos_aging_cycles, 1, 65535, "features.qos.aging_cycles"),
            "runtime_config": qos.get("runtime_config", False) is True,
            "masters": dict(build_qos_contract(master) for master in canonical["masters"]),
            "targets": dict(
                build_qos_contract_2(name, target) for (name, target) in items(canonical["targets"])
            ),
        }
        return {"fabric": defaults, "masters": masters, "targets": targets, "qos": qos_contract}
    except KeyError as error:
        raise Error(f"performance planning missing {stringify(error.args[0])}")


def mapping(value, label):
    if not isinstance(value, dict):
        reject_input(f"{label} must be a map")
    return value


def bounded(value, minimum, maximum, label):
    number = integer(value, label)
    if not minimum <= number <= maximum:
        reject_input(f"{label} must be in {stringify(minimum)}..{stringify(maximum)}")
    return number


def fifo_depth(value, label, *, allow_zero=True):
    number = integer(value, label)
    if allow_zero and number == 0:
        return 0
    if not (1 <= number <= 16 and intersection(number, number - 1) == 0):
        reject_input(f"{label} must be a power of two in 1..16")
    return number


def integer(value, label):
    try:
        if type(value) is int:
            return value
        return parse_int(stringify(value), 0)
    except (ValueError, TypeError):
        return reject_input(f"{label} must be an integer")


def reject_input(message):
    raise Error(message)
