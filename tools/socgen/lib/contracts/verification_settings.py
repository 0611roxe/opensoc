import re

import socgen.lib.diagnostics as diagnostics
from socgen.lib.support import (
    difference,
    freeze,
    has_value,
    immutable_model,
    match_pattern,
    parse_int,
    stringify,
)

FIELDS = [
    "features",
    "verification",
    "platform",
    "runtime_iterations",
    "runtime_profile",
    "cdc_features",
    "qos_features",
    "runtime_config_features",
    "clock_ratios",
    "random_phase",
    "reset_matrix",
    "fifo_states",
    "qos_enabled",
    "qos_policy",
    "qos_levels",
    "qos_aging_cycles",
    "qos_runtime_config",
]


@immutable_model
class Settings:
    def __init__(self, **values_):
        unknown = difference(list(values_.keys()), FIELDS)
        missing = difference(FIELDS, list(values_.keys()))
        if unknown:
            reject_input(f"unknown settings: {stringify(', '.join(map(stringify, unknown)))}")
        if missing:
            reject_input(f"missing settings: {stringify(', '.join(map(stringify, missing)))}")
        for field in FIELDS:
            setattr(self, field, self.deep_freeze(values_[field]))

    def deep_freeze(self, value):
        return freeze(value)


def resolve(config):
    mapping(config, "config")
    features = mapping(config.get("features", {}), "features")
    verification = mapping(config.get("verification", {}), "verification")
    platform_value = config.get("platform", {})
    if platform_value is None:
        platform = {}
    else:
        platform = mapping(platform_value, "platform")
    runtime_iterations = integer(
        verification.get("runtime_iterations", 1), "verification.runtime_iterations"
    )
    if not 1 <= runtime_iterations <= 100000:
        reject_input("verification.runtime_iterations must be 1..100000")
    runtime_mode = stringify(verification.get("runtime_mode", "sequential"))
    if runtime_mode not in [
        "sequential",
        "outstanding_read",
        "outstanding_write",
        "write_protocol",
    ]:
        reject_input(f"verification.runtime_mode {stringify(runtime_mode)} is unsupported")
    runtime_window = integer(verification.get("runtime_window", 1), "verification.runtime_window")
    if not 1 <= runtime_window <= 32:
        reject_input("verification.runtime_window must be 1..32")
    runtime_burst_length = integer(
        verification.get("runtime_burst_length", 1), "verification.runtime_burst_length"
    )
    if not 1 <= runtime_burst_length <= 256:
        reject_input("verification.runtime_burst_length must be 1..256")
    if runtime_burst_length != 1 and runtime_mode not in ["outstanding_read", "outstanding_write"]:
        reject_input(
            "verification.runtime_burst_length greater than 1 requires outstanding_read or outstanding_write"
        )
    runtime_target_stall_cycles = bounded(
        verification.get("runtime_target_stall_cycles", 0),
        range(0, 256 + 1),
        "verification.runtime_target_stall_cycles",
    )
    runtime_response_backpressure_period = integer(
        verification.get("runtime_response_backpressure_period", 0),
        "verification.runtime_response_backpressure_period",
    )
    if not (
        runtime_response_backpressure_period == 0
        or 2 <= runtime_response_backpressure_period <= 256
    ):
        reject_input("verification.runtime_response_backpressure_period must be 0 or 2..256")
    runtime_aw_w_gap_cycles = bounded(
        verification.get("runtime_aw_w_gap_cycles", 0),
        range(0, 256 + 1),
        "verification.runtime_aw_w_gap_cycles",
    )
    runtime_response_backpressure_cycles = bounded(
        verification.get("runtime_response_backpressure_cycles", 0),
        range(0, 256 + 1),
        "verification.runtime_response_backpressure_cycles",
    )
    runtime_region = (
        stringify(verification.get("runtime_region"))
        if verification.get("runtime_region") is not None
        else None
    )
    if runtime_region and (
        not match_pattern(runtime_region, re.compile("\\A[a-zA-Z][a-zA-Z0-9_]*\\Z"))
    ):
        reject_input("verification.runtime_region must be an identifier")
    runtime_profile = {
        "runtime_mode": runtime_mode,
        "runtime_window": runtime_window,
        "runtime_burst_length": runtime_burst_length,
        "runtime_target_stall_cycles": runtime_target_stall_cycles,
        "runtime_response_backpressure_period": runtime_response_backpressure_period,
        "runtime_aw_w_gap_cycles": runtime_aw_w_gap_cycles,
        "runtime_response_backpressure_cycles": runtime_response_backpressure_cycles,
        "runtime_region": runtime_region,
    }
    cdc_features = mapping(features.get("cdc", {}), "features.cdc")
    qos_features = mapping(features.get("qos", {}), "features.qos")
    runtime_config_features = mapping(features.get("runtime_config", {}), "features.runtime_config")

    def build_clock_ratio(ratio):
        value = stringify(ratio)
        if not match_pattern(value, re.compile("\\A[1-9][0-9]*:[1-9][0-9]*\\Z")):
            reject_input(f"features.cdc.clock_ratios contains invalid ratio {stringify(value)}")
        return value

    clock_ratios = [
        build_clock_ratio(ratio)
        for ratio in array(cdc_features.get("clock_ratios", ["1:1"]), "features.cdc.clock_ratios")
    ]
    random_phase = boolean(cdc_features.get("random_phase", False), "features.cdc.random_phase")
    reset_matrix = identifiers(cdc_features.get("reset_matrix", []), "features.cdc.reset_matrix")
    fifo_states = identifiers(cdc_features.get("fifo_states", []), "features.cdc.fifo_states")
    qos_enabled = boolean(qos_features.get("enabled", False), "features.qos.enabled")
    qos_policy = stringify(qos_features.get("policy", "disabled"))
    if qos_policy not in ["disabled", "fixed_priority_rr_aging"]:
        reject_input(f"unsupported QoS policy {stringify(qos_policy)}")
    qos_levels = bounded(
        qos_features.get("levels", 4 if has_value(qos_enabled) else 0),
        range(0, 4 + 1),
        "features.qos.levels",
    )
    qos_aging_cycles = integer(
        qos_features.get("aging_cycles", 128 if has_value(qos_enabled) else 0),
        "features.qos.aging_cycles",
    )
    if qos_aging_cycles < 0:
        reject_input("features.qos.aging_cycles must be non-negative")
    qos_runtime_config = boolean(
        qos_features.get("runtime_config", False), "features.qos.runtime_config"
    )
    return Settings(
        features=features,
        verification=verification,
        platform=platform,
        runtime_iterations=runtime_iterations,
        runtime_profile=runtime_profile,
        cdc_features=cdc_features,
        qos_features=qos_features,
        runtime_config_features=runtime_config_features,
        clock_ratios=clock_ratios,
        random_phase=random_phase,
        reset_matrix=reset_matrix,
        fifo_states=fifo_states,
        qos_enabled=qos_enabled,
        qos_policy=qos_policy,
        qos_levels=qos_levels,
        qos_aging_cycles=qos_aging_cycles,
        qos_runtime_config=qos_runtime_config,
    )


def mapping(value, label):
    if not isinstance(value, dict):
        reject_input(f"{label} must be a map")
    return value


def array(value, label):
    if not isinstance(value, list):
        reject_input(f"{label} must be an array")
    return value


def integer(value, label):
    try:
        if type(value) is int:
            return value
        return parse_int(stringify(value), 0)
    except (ValueError, TypeError):
        return reject_input(f"{label} must be an integer")


def bounded(value, range, label):
    parsed = integer(value, label)
    if parsed not in range:
        reject_input(f"{label} must be {stringify(range.start)}..{stringify(range.stop - 1)}")
    return parsed


def boolean(value, label):
    if not isinstance(value, bool):
        reject_input(f"{label} must be boolean")
    return value


def identifiers(value, label):

    def make_identifier(entry):
        parsed = stringify(entry)
        if not match_pattern(parsed, re.compile("\\A[a-zA-Z][a-zA-Z0-9_]*\\Z")):
            reject_input(f"{label} entry must be an identifier")
        return parsed

    return [make_identifier(entry) for entry in array(value, label)]


def reject_input(message):
    raise diagnostics.Error(
        message,
        code="SOCGEN-E100",
        context="verification settings normalization",
        hint="fix verification, CDC or QoS settings before topology planning",
    )
