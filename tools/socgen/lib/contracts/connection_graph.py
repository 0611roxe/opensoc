from collections import defaultdict

import socgen.lib.contracts.fragment_contract as fragment_contract
from socgen.lib.support import (
    as_dict,
    compact,
    flat_map_values,
    freeze,
    has_value,
    items,
    lookup,
    sorted_entries,
    stringify,
    subset,
    unique,
)


class Error(Exception):
    pass


def build(*, ir, instances, fragments, master_fragment=None, sideband_links=None):
    if sideband_links is None:
        sideband_links = []
    try:
        provider_fragments = index_fragments(fragments, "provider")
        instance_names = sorted([instance["name"] for instance in instances])
        if sorted(provider_fragments) != instance_names:
            fail_graph("provider fragment instance set does not match resolved instances")
        targets = {target["name"]: target for target in ir["targets"]}
        masters = {master["name"]: master for master in ir["masters"]}
        buses = validate_provider_buses(instances, provider_fragments, targets)
        initiators = validate_initiators(provider_fragments, masters)
        if has_value(master_fragment):
            master_bus = validate_master(master_fragment, masters["core"])
        interrupts = validate_interrupts(provider_fragments, ir["interrupts"])
        sidebands = validate_sidebands(provider_fragments, sideband_links)
        external_ports = validate_external_ports(provider_fragments, master_fragment)
        graph = {
            "schema": 1,
            "provider_fragments": {
                key: element.fingerprint() for (key, element) in provider_fragments.items()
            },
            "master_fragment": master_fragment.fingerprint()
            if master_fragment is not None
            else None,
            "bus_connections": buses,
            "initiator_connections": initiators,
            "master_connection": master_bus,
            "interrupt_connections": interrupts,
            "sideband_connections": sidebands,
            "external_ports": external_ports,
        }
        graph["sha256"] = fragment_contract.fingerprint(graph)
        return freeze(graph)
    except KeyError as error:
        return fail_graph(f"connection graph is missing {stringify(error.args[0])}")


def index_fragments(fragments, label):
    result = {}
    for fragment in fragments:
        contract = as_dict(fragment)
        name = contract["instance_name"]
        if name in result:
            fail_graph(f"duplicate {label} fragment instance {name}")
        result[name] = fragment
    return result


def validate_provider_buses(instances, fragments, targets):
    signals = {}

    def parse_instance(instance):
        name = instance["name"]
        endpoints = fragments[name].bus_endpoints
        if len(endpoints) != 1:
            fail_graph(f"provider fragment {name} must expose exactly one target bus endpoint")
        endpoint = endpoints[0]
        if endpoint["direction"] != "target":
            fail_graph(f"provider fragment {name} bus direction must be target")
        target_name = instance["target"]
        if endpoint["target"] != target_name:
            fail_graph(f"provider fragment {name} bus target mismatch")
        target = lookup(targets, target_name)
        if not has_value(target):
            fail_graph(f"provider fragment {name} references unknown target {target_name}")
        compare_endpoint(f"provider {name}", endpoint, target["endpoint"])
        if "local_index" in instance and endpoint.get("local_index") != instance["local_index"]:
            fail_graph(f"provider fragment {name} local index mismatch")
        signal = endpoint["signal"]
        if signal in signals:
            fail_graph(f"provider bus signal {signal} is driven by multiple instances")
        signals[signal] = name
        return [
            compact(
                {
                    "instance": name,
                    "endpoint": endpoint["name"],
                    "target": target_name,
                    "local_index": endpoint.get("local_index"),
                    "signal": signal,
                    "protocol": endpoint["protocol"],
                    "required": endpoint.get("required", True),
                }
            )
        ]

    return flat_map_values(
        parse_instance(instance)
        for instance in sorted_entries(instances, key=lambda instance: instance["name"])
    )


def validate_initiators(fragments, masters):
    endpoints = flat_map_values(element.initiator_endpoints for element in list(fragments.values()))
    names = [endpoint["name"] for endpoint in endpoints]
    if len(unique(names)) != len(names):
        fail_graph("provider initiator endpoints contain duplicate names")
    expected = sorted([name for name in list(masters.keys()) if name != "core"])
    if sorted_entries(names) != expected:
        fail_graph("provider initiator master set does not match resolved masters")

    def parse_endpoint(endpoint):
        name = endpoint["name"]
        compare_endpoint(f"initiator {name}", endpoint, masters[name]["endpoint"])
        return {
            "master": name,
            "endpoint": endpoint["name"],
            "signal": endpoint.get("signal", f"master_{name}"),
            "protocol": endpoint["protocol"],
            "required": endpoint.get("required", True),
        }

    return [
        parse_endpoint(endpoint)
        for endpoint in sorted_entries(endpoints, key=lambda endpoint: endpoint["name"])
    ]


def validate_master(fragment, core):
    contract = as_dict(fragment)
    if contract["instance_name"] != "core":
        fail_graph("master fragment identity must match core")
    endpoints = fragment.bus_endpoints
    if len(endpoints) != 1:
        fail_graph("master fragment must expose exactly one bus endpoint")
    endpoint = endpoints[0]
    if endpoint["direction"] not in ["initiator", "external_initiator"]:
        fail_graph("master fragment bus direction must be initiator")
    if endpoint["signal"] != fragment.master_signal:
        fail_graph("master fragment signal does not match master_signal")
    compare_endpoint("core master", endpoint, core["endpoint"])
    return {
        "master": "core",
        "endpoint": endpoint["name"],
        "signal": endpoint["signal"],
        "protocol": endpoint["protocol"],
        "external": endpoint["direction"] == "external_initiator",
        "required": endpoint.get("required", True),
    }


def validate_interrupts(fragments, resolved_interrupts):
    endpoints = flat_map_values(element.interrupt_outputs for element in list(fragments.values()))
    names = [endpoint["name"] for endpoint in endpoints]
    if len(unique(names)) != len(names):
        fail_graph("interrupt endpoints contain duplicate names")
    sources = flat_map_values(endpoint.get("sources", []) for endpoint in endpoints)
    if len(unique(sources)) != len(sources):
        fail_graph("PLIC source endpoints contain duplicate source IDs")
    expected_sources = sorted([interrupt["source"] for interrupt in resolved_interrupts])
    if sorted_entries(sources) != expected_sources:
        fail_graph("fragment PLIC source set does not match resolved interrupts")
    cpu_roles = [
        entry
        for entry in (endpoint.get("cpu_role") for endpoint in endpoints)
        if entry is not None and entry is not False
    ]
    for role in ["timer", "software", "external"]:
        if cpu_roles.count(role) != 1:
            fail_graph(f"simple SoC requires exactly one {stringify(role)} CPU interrupt endpoint")
    return [
        compact(
            {
                "endpoint": endpoint["name"],
                "role": endpoint["role"],
                "cpu_role": endpoint.get("cpu_role"),
                "sources": endpoint.get("sources", []),
                "signal": endpoint["signal"],
                "signal_kind": endpoint.get("signal_kind", "level"),
            }
        )
        for endpoint in sorted_entries(endpoints, key=lambda endpoint: endpoint["name"])
    ]


def validate_sidebands(fragments, links):
    endpoints = {
        endpoint["name"]: endpoint
        for endpoint in flat_map_values(
            element.sideband_endpoints for element in list(fragments.values())
        )
    }
    count = sum(len(fragment.sideband_endpoints) for fragment in list(fragments.values()))
    if len(endpoints) != count:
        fail_graph("sideband endpoints contain duplicate names")
    used = defaultdict(lambda: 0)

    def parse_link(link):
        source = lookup(endpoints, link["from"])
        sink = lookup(endpoints, link["to"])
        if not has_value(source):
            fail_graph(f"sideband source {stringify(link.get('from'))} does not exist")
        if not has_value(sink):
            fail_graph(f"sideband sink {stringify(link.get('to'))} does not exist")
        if source["direction"] != "source":
            fail_graph(f"sideband {stringify(link.get('from'))} must be a source")
        if sink["direction"] != "sink":
            fail_graph(f"sideband {stringify(link.get('to'))} must be a sink")
        if not (source["kind"] == sink["kind"] and source["kind"] == link["kind"]):
            fail_graph(
                f"sideband kind mismatch for {stringify(link.get('from'))} -> {stringify(link.get('to'))}"
            )
        used[source["name"]] += 1
        used[sink["name"]] += 1
        if lookup(used, source["name"]) > 1:
            fail_graph(f"sideband endpoint {stringify(source.get('name'))} has multiple links")
        if lookup(used, sink["name"]) > 1:
            fail_graph(f"sideband endpoint {stringify(sink.get('name'))} has multiple links")
        source_domain = source["clock_domain"]
        destination_domain = sink["clock_domain"]
        if source_domain == destination_domain:
            implementation = "direct"
        else:
            implementation = cdc_primitive(source["kind"])
        requested = link.get("cdc", "auto")
        if requested == "direct" and implementation != "direct":
            fail_graph(
                f"sideband {stringify(link.get('from'))} -> {stringify(link.get('to'))} requires CDC"
            )
        return {
            **subset(link, "kind", "from", "to", "cdc"),
            "source_domain": source_domain,
            "destination_domain": destination_domain,
            "implementation": implementation,
        }

    result = [
        parse_link(link)
        for link in sorted_entries(links, key=lambda link: [link["from"], link["to"]])
    ]
    for endpoint in endpoints.values():
        if not has_value(endpoint.get("required", False)):
            continue
        if lookup(used, endpoint["name"]) == 0:
            fail_graph(
                f"required sideband endpoint {stringify(endpoint.get('name'))} is not connected"
            )
    return result


def cdc_primitive(kind):
    if kind == "dma_request":
        return "ocn_dma_req_ack_cdc"
    return fail_graph(f"no CDC primitive is registered for sideband kind {stringify(kind)}")


def validate_external_ports(fragments, master_fragment):
    owners = defaultdict(list)

    def parse_all(fragment):
        return [[as_dict(fragment)["instance_name"], port] for port in fragment.external_ports]

    all_ = flat_map_values(parse_all(fragment) for fragment in list(fragments.values()))
    if has_value(master_fragment):
        all_.extend([["core", port] for port in master_fragment.external_ports])
    contracts = {}
    for owner, port in items(all_):
        name = port["name"]
        contract = subset(
            port,
            "kind",
            "direction",
            "width",
            "packed",
            "electrical_kind",
            "required",
            "default_policy",
        )
        if name in contracts and contracts[name] != contract:
            fail_graph(f"external port {name} has conflicting contracts")
        contracts[name] = contract
        owners[name].append(owner)
    return [
        {"name": name, "owners": sorted_entries(owners[name]), **contracts[name]}
        for name in sorted(contracts)
    ]


def compare_endpoint(label, actual, expected):
    for field in [
        "protocol",
        "address_width",
        "data_width",
        "id_width",
        "user_width",
        "clock_domain",
    ]:
        if not (field in actual and field in expected):
            continue
        if actual[field] != expected[field]:
            fail_graph(f"{label} {field} mismatch")
    return ["protocol", "address_width", "data_width", "id_width", "user_width", "clock_domain"]


def fail_graph(message):
    raise Error(message)
