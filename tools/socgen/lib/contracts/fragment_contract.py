import re

from socgen.lib.support import (
    compact,
    compact_json,
    content_hash,
    difference,
    dig,
    enumerate_values,
    filtered,
    group_by,
    has_value,
    lookup,
    match_pattern,
    sorted_entries,
    stringify,
    unique,
)

ABI = 2
IDENTIFIER = re.compile("\\A[a-zA-Z_][a-zA-Z0-9_.]*\\Z")
RTL_IDENTIFIER = re.compile("\\A[a-zA-Z_][a-zA-Z0-9_]*\\Z")
SIGNAL_REFERENCE = re.compile("\\A[a-zA-Z_][a-zA-Z0-9_]*(?:\\[[0-9]+\\])?\\Z")
PROTOCOLS = ["axi4", "ahb_lite", "apb3", "apb4"]
BUS_DIRECTIONS = ["initiator", "target", "external_initiator", "external_target"]
PORT_DIRECTIONS = ["input", "output", "inout", "master", "slave"]
SIGNAL_KINDS = ["level", "pulse", "req_ack", "bus"]


def bind_identity(*, binding, instance):
    adapter = binding["adapter"]
    adapter_abi = binding["abi"]
    instance_name = instance["name"]
    provider_type = instance["type"]
    provider_variant = instance.get("provider") or dig(instance, "providers", "rtl") or adapter
    validate_identifier(adapter, "adapter", rtl=True)
    validate_positive_integer(adapter_abi, "adapter ABI")
    validate_identifier(instance_name, "instance name")
    validate_identifier(provider_type, "provider type", rtl=True)
    if not (isinstance(provider_variant, str) and bool(provider_variant)):
        raise ValueError("provider variant must be a non-empty string")
    return {
        "fragment_abi": ABI,
        "adapter": adapter,
        "adapter_abi": adapter_abi,
        "instance_name": instance_name,
        "provider_type": provider_type,
        "provider_variant": provider_variant,
    }


def validate_identity(identity, *, allow_unbound):
    if allow_unbound and all(element is None for element in list(identity.values())):
        return None
    if identity.get("fragment_abi") != ABI:
        raise ValueError(f"fragment ABI must be {stringify(ABI)}")
    validate_identifier(identity.get("adapter"), "adapter", rtl=True)
    validate_positive_integer(identity.get("adapter_abi"), "adapter ABI")
    validate_identifier(identity.get("instance_name"), "instance name")
    validate_identifier(identity.get("provider_type"), "provider type", rtl=True)
    if not (
        isinstance(identity.get("provider_variant"), str) and bool(identity.get("provider_variant"))
    ):
        raise ValueError("provider variant must be a non-empty string")


def validate_text_array(value, field):
    validate_array(value, field)
    for entry, index in enumerate_values(value):
        if not (isinstance(entry, str) and bool(entry)):
            raise ValueError(f"fragment {field}[{index}] must be a non-empty string")
    return value


def validate_sources(value, field):
    validate_text_array(value, field)
    duplicates = list(
        filtered(
            group_by(value, key=lambda element: element), lambda _entry, matches: len(matches) > 1
        ).keys()
    )
    if duplicates:
        raise ValueError(
            f"fragment {field} contains duplicates: {stringify(','.join(map(stringify, duplicates)))}"
        )


def validate_hash_array(value, field):
    validate_array(value, field)
    for entry, index in enumerate_values(value):
        if not isinstance(entry, dict):
            raise ValueError(f"fragment {field}[{index}] must be a hash")
        if not all(isinstance(k, str) for k in entry):
            raise ValueError(f"fragment {field}[{index}] keys must be strings")
    return value


def validate_bus_endpoints(value):
    validate_hash_array(value, "bus_endpoints")
    validate_unique_names(value, "bus_endpoints")
    allowed = [
        "name",
        "direction",
        "protocol",
        "signal",
        "target",
        "local_index",
        "address_width",
        "data_width",
        "id_width",
        "user_width",
        "clock_domain",
        "reset_domain",
        "required",
    ]
    for endpoint, index in enumerate_values(value):
        validate_known_keys(endpoint, allowed, f"bus_endpoints[{index}]")
        validate_identifier(endpoint.get("name"), f"bus_endpoints[{index}].name")
        if endpoint.get("direction") not in BUS_DIRECTIONS:
            raise ValueError(f"bus_endpoints[{index}].direction is unsupported")
        if endpoint.get("protocol") not in PROTOCOLS:
            raise ValueError(f"bus_endpoints[{index}].protocol is unsupported")
        validate_signal(endpoint.get("signal"), f"bus_endpoints[{index}].signal")
        validate_identifier(
            endpoint.get("clock_domain"), f"bus_endpoints[{index}].clock_domain", rtl=True
        )
        if "reset_domain" in endpoint:
            validate_identifier(
                endpoint.get("reset_domain"), f"bus_endpoints[{index}].reset_domain", rtl=True
            )
        for width in ["address_width", "data_width"]:
            if width in endpoint:
                validate_positive_integer(
                    lookup(endpoint, width), f"bus_endpoints[{index}].{width}"
                )
        for width in ["id_width", "user_width"]:
            if width in endpoint:
                validate_nonnegative_integer(
                    lookup(endpoint, width), f"bus_endpoints[{index}].{width}"
                )
        if "required" in endpoint:
            validate_boolean(endpoint.get("required"), f"bus_endpoints[{index}].required")
    return value


def validate_external_ports(value):
    validate_hash_array(value, "external_ports")
    validate_unique_names(value, "external_ports")
    allowed = [
        "name",
        "kind",
        "direction",
        "width",
        "packed",
        "instance",
        "electrical_kind",
        "required",
        "default_policy",
    ]
    for port, index in enumerate_values(value):
        validate_known_keys(port, allowed, f"external_ports[{index}]")
        validate_identifier(port.get("name"), f"external_ports[{index}].name", rtl=True)
        if port.get("direction") not in PORT_DIRECTIONS:
            raise ValueError(f"external_ports[{index}].direction is unsupported")
        kind = port.get("kind", "signal")
        if kind not in ["signal", "bus"]:
            raise ValueError(f"external_ports[{index}].kind is unsupported")
        if kind == "bus":
            if port.get("direction") not in ["master", "slave"]:
                raise ValueError(f"external_ports[{index}] bus direction must be master or slave")
        else:
            validate_positive_integer(port.get("width"), f"external_ports[{index}].width")
            if "default_policy" in port:
                policy = port.get("default_policy")
                if policy not in ["idle_low", "idle_high", "clock_100ns", "reset_vector"]:
                    raise ValueError(f"external_ports[{index}].default_policy is unsupported")
                if port.get("direction") != "input":
                    raise ValueError(f"external_ports[{index}] output cannot have a default policy")
        if "packed" in port:
            validate_boolean(port.get("packed"), f"external_ports[{index}].packed")
        if "required" in port:
            validate_boolean(port.get("required"), f"external_ports[{index}].required")
    return value


def validate_interrupt_endpoints(value, field):
    validate_hash_array(value, field)
    validate_unique_names(value, field)
    allowed = [
        "name",
        "role",
        "cpu_role",
        "signal",
        "width",
        "sources",
        "source_domain",
        "destination_domain",
        "signal_kind",
        "required",
    ]
    for endpoint, index in enumerate_values(value):
        validate_known_keys(endpoint, allowed, f"{field}[{index}]")
        validate_identifier(endpoint.get("name"), f"{field}[{index}].name")
        validate_identifier(endpoint.get("role"), f"{field}[{index}].role", rtl=True)
        validate_signal(endpoint.get("signal"), f"{field}[{index}].signal")
        if "width" in endpoint:
            validate_positive_integer(endpoint.get("width"), f"{field}[{index}].width")
        if "sources" in endpoint:
            validate_array(endpoint.get("sources"), f"{field}[{index}].sources")
            for source in endpoint.get("sources"):
                validate_positive_integer(source, f"{field}[{index}].source")
            if len(unique(endpoint.get("sources"))) != len(endpoint.get("sources")):
                raise ValueError(f"{field}[{index}].sources contains duplicates")
        for domain in ["source_domain", "destination_domain"]:
            if domain in endpoint:
                validate_identifier(
                    lookup(endpoint, domain), f"{field}[{index}].{domain}", rtl=True
                )
        signal_kind = endpoint.get("signal_kind", "level")
        if signal_kind not in SIGNAL_KINDS:
            raise ValueError(f"{field}[{index}].signal_kind is unsupported")
        if "required" in endpoint:
            validate_boolean(endpoint.get("required"), f"{field}[{index}].required")
    return value


def validate_initiator_endpoints(value):
    validate_hash_array(value, "initiator_endpoints")
    validate_unique_names(value, "initiator_endpoints")
    allowed = [
        "name",
        "protocol",
        "signal",
        "clock_domain",
        "reset_domain",
        "address_width",
        "data_width",
        "id_width",
        "user_width",
        "required",
    ]
    for endpoint, index in enumerate_values(value):
        validate_known_keys(endpoint, allowed, f"initiator_endpoints[{index}]")
        validate_identifier(endpoint.get("name"), f"initiator_endpoints[{index}].name")
        if endpoint.get("protocol") not in PROTOCOLS:
            raise ValueError(f"initiator_endpoints[{index}].protocol is unsupported")
        if "signal" in endpoint:
            validate_signal(endpoint.get("signal"), f"initiator_endpoints[{index}].signal")
        validate_identifier(
            endpoint.get("clock_domain"), f"initiator_endpoints[{index}].clock_domain", rtl=True
        )
        for width in ["address_width", "data_width"]:
            if width in endpoint:
                validate_positive_integer(
                    lookup(endpoint, width), f"initiator_endpoints[{index}].{width}"
                )
        for width in ["id_width", "user_width"]:
            if width in endpoint:
                validate_nonnegative_integer(
                    lookup(endpoint, width), f"initiator_endpoints[{index}].{width}"
                )
        if "required" in endpoint:
            validate_boolean(endpoint.get("required"), f"initiator_endpoints[{index}].required")
    return value


def validate_sideband_endpoints(value):
    validate_hash_array(value, "sideband_endpoints")
    validate_unique_names(value, "sideband_endpoints")
    allowed = [
        "name",
        "kind",
        "direction",
        "request",
        "single",
        "ack",
        "signal",
        "width",
        "clock_domain",
        "reset_domain",
        "signal_kind",
        "required",
    ]
    for endpoint, index in enumerate_values(value):
        validate_known_keys(endpoint, allowed, f"sideband_endpoints[{index}]")
        validate_identifier(endpoint.get("name"), f"sideband_endpoints[{index}].name")
        validate_identifier(endpoint.get("kind"), f"sideband_endpoints[{index}].kind", rtl=True)
        if endpoint.get("direction") not in ["source", "sink"]:
            raise ValueError(f"sideband_endpoints[{index}].direction is unsupported")
        validate_identifier(
            endpoint.get("clock_domain"), f"sideband_endpoints[{index}].clock_domain", rtl=True
        )
        for signal in ["request", "single", "ack", "signal"]:
            if signal in endpoint:
                validate_signal(lookup(endpoint, signal), f"sideband_endpoints[{index}].{signal}")
        if "width" in endpoint:
            validate_positive_integer(endpoint.get("width"), f"sideband_endpoints[{index}].width")
        if "required" in endpoint:
            validate_boolean(endpoint.get("required"), f"sideband_endpoints[{index}].required")
    return value


def validate_connections(value, field):
    validate_hash_array(value, field)
    allowed = ["name", "kind", "from", "to", "required", "default_policy"]
    for connection, index in enumerate_values(value):
        validate_known_keys(connection, allowed, f"{field}[{index}]")
        if "name" in connection:
            validate_identifier(connection.get("name"), f"{field}[{index}].name")
        validate_identifier(connection.get("kind"), f"{field}[{index}].kind", rtl=True)
        validate_identifier(connection.get("from"), f"{field}[{index}].from")
        validate_identifier(connection.get("to"), f"{field}[{index}].to")
        if "required" in connection:
            validate_boolean(connection.get("required"), f"{field}[{index}].required")
    return value


def canonicalize_hash(identity, payload, *, endpoint_fields):
    result = {**identity, **payload}
    for field in endpoint_fields:
        result[field] = sorted_entries(
            result[field], key=lambda entry: [entry.get("name", ""), compact_json(canonical(entry))]
        )
    return canonical(result)


def fingerprint(value):
    return content_hash(compact_json(canonical(value)))


def canonical(value):
    if isinstance(value, dict):
        return {key: canonical(value[key]) for key in sorted(value)}
    if isinstance(value, list):
        return [canonical(entry) for entry in value]
    return value


def validate_array(value, field):
    if not isinstance(value, list):
        raise ValueError(f"fragment {field} must be an array")


def validate_unique_names(value, field):
    names = [entry.get("name") for entry in value]
    duplicates = list(
        filtered(
            group_by(compact(names), key=lambda element: element),
            lambda _name, matches: len(matches) > 1,
        ).keys()
    )
    if duplicates:
        raise ValueError(
            f"fragment {field} contains duplicate names: {stringify(','.join(map(stringify, duplicates)))}"
        )


def validate_known_keys(value, allowed, field):
    unknown = difference(list(value.keys()), allowed)
    if unknown:
        raise ValueError(
            f"fragment {field} contains unknown fields: {stringify(','.join(map(stringify, unknown)))}"
        )


def validate_identifier(value, field, *, rtl=False):
    if has_value(rtl):
        pattern = RTL_IDENTIFIER
    else:
        pattern = IDENTIFIER
    if not (isinstance(value, str) and match_pattern(value, pattern)):
        raise ValueError(f"{field} must be a valid identifier")


def validate_signal(value, field):
    if not (isinstance(value, str) and match_pattern(value, SIGNAL_REFERENCE)):
        raise ValueError(f"{field} must be a valid signal reference")


def validate_positive_integer(value, field):
    if not (type(value) is int and value > 0):
        raise ValueError(f"{field} must be a positive integer")


def validate_nonnegative_integer(value, field):
    if not (type(value) is int and value >= 0):
        raise ValueError(f"{field} must be a non-negative integer")


def validate_boolean(value, field):
    if not isinstance(value, bool):
        raise ValueError(f"{field} must be boolean")
