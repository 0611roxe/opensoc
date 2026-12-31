import copy
import re
from dataclasses import dataclass

from socgen.lib.support import (
    freeze,
    has_value,
    inspect_value,
    items,
    lookup,
    match_pattern,
    read_yaml_file,
    replace_text,
    sorted_entries,
    stringify,
    subset,
    unique,
)


class Error(Exception):
    pass


DIRECTIONS = ["ingress", "target"]
PROTOCOLS = ["axi4", "axi4_lite", "ahb_lite", "apb3", "apb4"]
RELATIONS = ["any", "equal", "narrower", "wider", "different"]
EFFECT_VALUES = ["keep", "endpoint", "fabric"]
COST_FIELDS = ["area", "latency", "blocking", "cdc", "resource"]


def load(path):
    try:
        catalog = read_yaml_file(path)
        if not isinstance(catalog, dict):
            reject_input("catalog must be a map")
        if catalog.get("schema") != 1:
            reject_input("unsupported catalog schema")
        if catalog.get("kind") != "socgen_adapter_catalog":
            reject_input("catalog kind must be socgen_adapter_catalog")
        profiles = catalog.get("cost_profiles")
        if not (isinstance(profiles, dict) and bool(profiles)):
            reject_input("catalog cost_profiles must be a non-empty map")
        for name, weights in items(profiles):
            validate_cost(f"profile {name}", weights, positive=True)
        default_profile = stringify(catalog.get("default_profile"))
        if default_profile not in profiles:
            reject_input("catalog default_profile is undefined")
        rules = catalog.get("rules")
        if not (isinstance(rules, list) and bool(rules)):
            reject_input("catalog rules must be a non-empty array")
        names = []
        for index, rule in enumerate(rules):
            if not isinstance(rule, dict):
                reject_input(f"rule[{index}] must be a map")
            name = stringify(rule.get("name"))
            if not match_pattern(name, re.compile("\\A[a-z][a-z0-9_]*\\Z")):
                reject_input(f"rule[{index}].name is invalid")
            if name in names:
                reject_input(f"duplicate rule {name}")
            names.append(name)
            if rule.get("direction") not in DIRECTIONS:
                reject_input(f"rule {name} has invalid direction")
            if not (type(rule.get("order")) is int and rule.get("order") >= 0):
                reject_input(f"rule {name}.order must be a non-negative integer")
            validate_match(name, rule.get("match", {}))
            validate_effect(name, rule.get("effect", {}))
            validate_cost(f"rule {name}", rule.get("cost"))
            adapter = stringify(rule.get("adapter", name))
            if not match_pattern(adapter, re.compile("\\A[a-z][a-z0-9_%]*\\Z")):
                reject_input(f"rule {name}.adapter is invalid")
        return catalog
    except OSError as e:
        return reject_input(f"adapter catalog does not exist: {stringify(e)}")
    except ValueError as e:
        return reject_input(f"adapter catalog YAML is invalid: {stringify(e)}")


@dataclass(frozen=True, kw_only=True)
class AdapterPlans:
    """Selected chains and cost decisions before performance stages are inserted."""

    masters: dict[str, dict]
    targets: dict[str, dict]


def plan_endpoints(
    catalog: dict,
    fabric: dict,
    *,
    masters: dict[str, dict],
    targets: dict[str, dict],
    profile: str | None = None,
) -> AdapterPlans:
    return AdapterPlans(
        masters=freeze(
            {
                name: plan_ingress(catalog, port, fabric, profile=profile)
                for name, port in masters.items()
            }
        ),
        targets=freeze(
            {
                name: plan_target(catalog, port, fabric, profile=profile)
                for name, port in targets.items()
            }
        ),
    )


def plan_ingress(catalog, endpoint, fabric, *, profile=None):
    goal = {
        "protocol": "axi4",
        "data_width": fabric["data_width"],
        "id_width": fabric["local_id_width"],
        "clock_domain": fabric["clock_domain"],
    }
    return plan(catalog, "ingress", endpoint, fabric, goal, profile=profile)


def plan_target(catalog, endpoint, fabric, *, profile=None):
    goal = {
        "protocol": endpoint["protocol"],
        "data_width": endpoint["data_width"],
        "id_width": endpoint["id_width"],
        "clock_domain": endpoint["clock_domain"],
    }
    return plan(catalog, "target", endpoint, fabric, goal, profile=profile)


def endpoint_capabilities(endpoint):
    protocol = endpoint["protocol"]
    if protocol == "axi4":
        defaults = {
            "burst_types": ["fixed", "incr", "wrap"],
            "max_burst_length": 256,
            "max_outstanding": 4,
            "ordering": "per_id",
            "posted_write": False,
            "response": "axi_resp",
        }
    elif protocol == "ahb_lite":
        defaults = {
            "burst_types": [
                "single",
                "incr",
                "wrap4",
                "incr4",
                "wrap8",
                "incr8",
                "wrap16",
                "incr16",
            ],
            "max_burst_length": 16,
            "max_outstanding": 1,
            "ordering": "in_order",
            "posted_write": False,
            "response": "ahb_two_cycle_error",
        }
    else:
        defaults = {
            "burst_types": ["single"],
            "max_burst_length": 1,
            "max_outstanding": 1,
            "ordering": "in_order",
            "posted_write": False,
            "response": "pslverr",
        }
    transaction = {key: value for (key, value) in items(endpoint.get("transaction", {}))}
    return {
        **{**defaults, **transaction},
        **{
            "protocol": protocol,
            "data_width": endpoint["data_width"],
            "id_width": endpoint["id_width"],
            "clock_domain": endpoint["clock_domain"],
            "reset_owner": endpoint.get("reset_owner", "soc"),
            "isolation": endpoint.get("isolation", False),
        },
    }


def plan(catalog, direction, endpoint, fabric, goal, *, profile=None):
    original = copy.copy(endpoint)
    if direction == "ingress":
        state = subset(endpoint, "protocol", "data_width", "id_width", "clock_domain")
    else:
        state = {
            "protocol": "axi4",
            "data_width": fabric["data_width"],
            "id_width": fabric["target_id_width"],
            "clock_domain": fabric["clock_domain"],
        }
    applicable = sorted(
        [
            rule
            for rule in catalog["rules"]
            if rule.get("direction") == direction
            and matches_ok(rule.get("match", {}), original, fabric)
        ],
        key=lambda rule: [rule.get("order"), rule.get("name")],
    )
    orders = [rule.get("order") for rule in applicable]
    if len(unique(orders)) != len(orders):
        reject_input(f"{stringify(direction)} adapter order conflict for {endpoint['name']}")
    profile_name = stringify(profile or catalog["default_profile"])
    weights = lookup(catalog["cost_profiles"], profile_name)
    if not has_value(weights):
        reject_input(f"unknown adapter cost profile {stringify(profile_name)}")
    if (
        direction == "target"
        and original["protocol"] in ["apb3", "apb4"]
        and (not any(rule.get("response", "") == "first_error_aggregate" for rule in applicable))
    ):
        reject_input(f"target adapter chain for {endpoint['name']} lacks first-error aggregation")
    candidates = search_candidates(applicable, state, original, fabric, goal, direction)
    if not candidates:
        mismatch = "; ".join(map(stringify, terminal_mismatch(state, goal)))
        reject_input(
            f"no legal {stringify(direction)} adapter chain for {endpoint['name']}: {stringify(mismatch)}"
        )
    for candidate in candidates:
        candidate["weighted_cost"] = weighted_cost(candidate.get("cost"), weights)
    minimum = min([candidate.get("weighted_cost") for candidate in candidates])
    winners = [candidate for candidate in candidates if candidate.get("weighted_cost") == minimum]

    def build_unique_chain(candidate):
        return [rule.get("name") for rule in candidate.get("rules")]

    unique_chains = unique([build_unique_chain(candidate) for candidate in winners])
    if len(unique_chains) > 1:
        reject_input(
            f"ambiguous minimum-cost {stringify(direction)} adapter chain for {endpoint['name']}: {stringify(' | '.join(map(stringify, ['->'.join(map(stringify, chain)) for chain in unique_chains])))}"
        )
    selected = min(
        winners,
        key=lambda candidate: [
            [rule.get("order"), rule.get("name")] for rule in candidate.get("rules")
        ],
        default=None,
    )
    chain = [
        expand_adapter(rule.get("adapter", rule["name"]), original, fabric)
        for rule in selected.get("rules")
    ]
    if not chain:
        chain = ["direct"]
    selected_names = [rule.get("name") for rule in selected.get("rules")]

    def build_decision(rule):
        applicable_rule = rule in applicable
        return {
            "rule": rule.get("name"),
            "adapter": expand_adapter(rule.get("adapter", rule["name"]), original, fabric),
            "selected": rule.get("name") in selected_names,
            "reason": "endpoint_match_rejected"
            if not has_value(applicable_rule)
            else "minimum_cost_legal_path"
            if rule.get("name") in selected_names
            else "higher_cost_or_redundant_path",
        }

    decisions = [
        build_decision(rule)
        for rule in sorted(
            [rule for rule in catalog["rules"] if rule.get("direction") == direction],
            key=lambda rule: [rule.get("order"), rule.get("name")],
        )
    ]
    return {
        "chain": chain,
        "endpoint_capabilities": endpoint_capabilities(original),
        "final_state": selected.get("state"),
        "cost": {**selected.get("cost"), **{"profile": profile_name, "total": minimum}},
        "decisions": decisions,
        "constraints": required_constraints(direction, original, fabric),
    }


def search_candidates(rules, initial_state, endpoint, fabric, goal, direction):
    candidates = []

    def build_visit(index, state, selected):
        if index == len(rules):
            if not terminal_mismatch(state, goal) and legal_chain_ok(
                selected, direction, endpoint, fabric
            ):

                def build_cost(field):
                    return [field, sum(rule["cost"][field] for rule in selected)]

                cost = dict(build_cost(field) for field in COST_FIELDS)
                candidates.append({"rules": selected, "state": state, "cost": cost})
            return None
        rule = lookup(rules, index)
        visit(index + 1, state, selected)
        next_state = copy.copy(state)
        apply_effect(next_state, rule.get("effect", {}), endpoint, fabric)
        return visit(index + 1, next_state, selected + [rule])

    visit = build_visit
    visit(0, initial_state, [])
    return candidates


def terminal_mismatch(state, goal):
    return [
        entry
        for entry in (
            f"{field}={inspect_value(lookup(state, field))}, expected {inspect_value(expected)}"
            if lookup(state, field) != expected
            else None
            for (field, expected) in items(goal)
        )
        if entry is not None and entry is not False
    ]


def legal_chain_ok(rules, direction, endpoint, fabric):
    adapters = [
        expand_adapter(rule.get("adapter", rule["name"]), endpoint, fabric) for rule in rules
    ]
    constraints = required_constraints(direction, endpoint, fabric)
    if not all(adapter in adapters for adapter in constraints["required_adapters"]):
        return False
    if constraints["first_error_aggregate"] and (
        not any(rule.get("response", "") == "first_error_aggregate" for rule in rules)
    ):
        return False
    return True


def required_constraints(direction, endpoint, fabric):
    required = []
    first_error = False
    cdc_required = endpoint["clock_domain"] != fabric["clock_domain"] or endpoint.get(
        "force_cdc", False
    )
    if has_value(cdc_required):
        if direction == "ingress":
            required.append("axi_ingress_cdc")
        if direction == "target" and endpoint["protocol"] in ["axi4", "ahb_lite"]:
            required.append("axi_target_cdc")
    if direction == "target":
        if endpoint["protocol"] == "apb3" or endpoint["protocol"] == "apb4":
            required.append("axi_burst_splitter")
            first_error = True
        elif endpoint["protocol"] == "ahb_lite":
            required.append("axi_burst_limiter")
            first_error = True
        elif endpoint["protocol"] == "axi4":
            if endpoint["data_width"] < fabric["data_width"]:
                required.append("axi_burst_limiter")
                first_error = True
    return {
        "required_adapters": required,
        "first_error_aggregate": first_error,
        "cdc_required": cdc_required,
    }


def weighted_cost(cost, weights):
    return sum(cost[field] * weights[field] for field in COST_FIELDS)


def validate_cost(label, cost, *, positive=False):
    if not (isinstance(cost, dict) and sorted(cost) == sorted_entries(COST_FIELDS)):
        reject_input(f"{label}.cost must define {stringify(','.join(map(stringify, COST_FIELDS)))}")
    for field, value in items(cost):
        if not (type(value) is int and value >= 0):
            reject_input(f"{label}.cost.{field} must be a non-negative integer")
    if positive and all(element == 0 for element in list(cost.values())):
        return reject_input(f"{label}.cost must contain a positive weight")


def validate_match(name, match):
    if not isinstance(match, dict):
        reject_input(f"rule {name}.match must be a map")
    protocols = match.get("protocols")
    if protocols is None:
        protocols = []
    elif not isinstance(protocols, list):
        protocols = [protocols]
    for protocol in protocols:
        if protocol not in PROTOCOLS:
            reject_input(f"rule {name} has unsupported match protocol {protocol}")
    for field in ["width_relation", "id_relation"]:
        if field not in match:
            continue
        if lookup(match, field) not in RELATIONS:
            reject_input(f"rule {name}.{field} is invalid")
    if "cdc_required" not in match:
        return None
    if not isinstance(match.get("cdc_required"), bool):
        return reject_input(f"rule {name}.cdc_required must be boolean")


def validate_effect(name, effect):
    if not isinstance(effect, dict):
        reject_input(f"rule {name}.effect must be a map")
    for field, value in items(effect):
        if field not in ["protocol", "data_width", "id_width", "clock_domain"]:
            reject_input(f"rule {name} has unsupported effect field {field}")
        if type(value) is int or value in EFFECT_VALUES:
            continue
        if field == "protocol" and value in PROTOCOLS:
            continue
        reject_input(f"rule {name}.effect.{field} is invalid")
    return effect


def matches_ok(match, endpoint, fabric):
    if match.get("protocols") and endpoint["protocol"] not in match.get("protocols"):
        return False
    if match.get("endpoint_widths") and endpoint["data_width"] not in match.get("endpoint_widths"):
        return False
    if match.get("fabric_widths") and fabric["data_width"] not in match.get("fabric_widths"):
        return False
    if match.get("width_relation") and (
        not relation_ok(match.get("width_relation"), endpoint["data_width"], fabric["data_width"])
    ):
        return False
    if match.get("id_relation") and (
        not relation_ok(
            match.get("id_relation"),
            endpoint["id_width"],
            fabric["local_id_width"]
            if endpoint["direction"] == "ingress"
            else fabric["target_id_width"],
        )
    ):
        return False
    required_cdc = endpoint["clock_domain"] != fabric["clock_domain"] or endpoint.get(
        "force_cdc", False
    )
    if "cdc_required" in match and match.get("cdc_required") != required_cdc:
        return False
    return True


def relation_ok(relation, left, right):
    if relation == "any":
        return True
    if relation == "equal":
        return left == right
    if relation == "narrower":
        return left < right
    if relation == "wider":
        return left > right
    return left != right


def apply_effect(state, effect, endpoint, fabric):
    for field, value in items(effect):
        key = field
        if value == "keep":
            state[key] = state[key]
        elif value == "endpoint":
            state[key] = endpoint[key]
        elif value == "fabric":
            if key == "data_width":
                state[key] = fabric["data_width"]
            elif key == "id_width":
                if endpoint["direction"] == "ingress":
                    state[key] = fabric["local_id_width"]
                else:
                    state[key] = fabric["target_id_width"]
            elif key == "clock_domain":
                state[key] = fabric["clock_domain"]
            elif key == "protocol":
                state[key] = "axi4"
            else:
                state[key] = None
        else:
            state[key] = value
    return effect


def expand_adapter(template, endpoint, fabric):
    return replace_text(
        replace_text(stringify(template), "%endpoint_id%", stringify(endpoint["id_width"])),
        "%fabric_id%",
        stringify(
            fabric["local_id_width"]
            if endpoint["direction"] == "ingress"
            else fabric["target_id_width"]
        ),
    )


def reject_input(message):
    raise Error(message)
