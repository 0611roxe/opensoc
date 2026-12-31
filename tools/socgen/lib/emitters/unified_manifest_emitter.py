from socgen.lib.support import (
    difference,
    dig,
    pretty_json,
    sorted_entries,
    stringify,
    subset,
)


class Error(Exception):
    pass


def emit(ir):
    try:
        outputs = {
            "soc_manifest.json": {
                "schema": 1,
                "config": ir["config"],
                "config_schema": ir["config_schema"],
                "backend": ir["backend"],
                "pipeline": ir["pipeline"],
                "fabric": ir["fabric"],
                "counts": {
                    "masters": len(ir["masters"]),
                    "targets": len(ir["targets"]),
                    "regions": len(ir["regions"]),
                    "interrupts": len(ir["interrupts"]),
                    "clock_domains": len(ir["clock_domains"]),
                },
            },
            "soc_address_map.json": {
                "schema": 1,
                "config": ir["config"],
                "regions": [
                    {
                        **subset(
                            region,
                            "name",
                            "index",
                            "start",
                            "end",
                            "target",
                            "target_index",
                            "access",
                            "attributes",
                        ),
                        **{"size": difference(region["end"], region["start"])},
                    }
                    for region in sorted_entries(ir["regions"], key=lambda region: region["index"])
                ],
            },
            "soc_irq_map.json": {
                "schema": 1,
                "config": ir["config"],
                "interrupts": sorted_entries(
                    ir["interrupts"], key=lambda irq: [irq["source"], irq["name"]]
                ),
            },
            "soc_clock_reset_map.json": {
                "schema": 1,
                "config": ir["config"],
                "clock_domains": ir["clock_domains"],
                "masters": endpoint_domains(ir["masters"]),
                "targets": endpoint_domains(ir["targets"]),
                "peripherals": [
                    subset(entry, "name", "clock_domain", "clock_bindings", "reset_bindings")
                    for entry in sorted_entries(ir["peripherals"], key=lambda entry: entry["name"])
                ],
            },
            "soc_provider_manifest.json": {
                "schema": 1,
                "config": ir["config"],
                "ip_manifests": ir["providers"],
                "master_implementations": dig(ir, "source_contract", "master_implementations")
                or [],
                "instances": dig(ir, "source_contract", "project_resolution", "instances") or [],
                "fragment_contracts": dig(
                    ir, "source_contract", "project_resolution", "fragment_contracts"
                )
                or {},
            },
        }
        return {key: pretty_json(canonical(document)) + "\n" for (key, document) in outputs.items()}
    except KeyError as error:
        raise Error(f"resolved IR missing {stringify(error.args[0])}")


def endpoint_domains(entries):

    def make_endpoint_domain(entry):
        endpoint = entry["endpoint"]
        return {
            "name": entry["name"],
            "index": entry["index"],
            "clock_domain": endpoint["clock_domain"],
            "protocol": endpoint["protocol"],
            "data_width": endpoint["data_width"],
            "id_width": endpoint.get("id_width", 0),
        }

    return [
        make_endpoint_domain(entry)
        for entry in sorted_entries(entries, key=lambda entry: entry["index"])
    ]


def canonical(value):
    if isinstance(value, dict):

        def build_key(key):
            if key in value:
                source_key = key
            else:
                source_key = key
            return [key, canonical(value[source_key])]

        return dict(
            build_key(key) for key in sorted([stringify(element) for element in list(value.keys())])
        )
    if isinstance(value, list):
        return [canonical(entry) for entry in value]
    return value
