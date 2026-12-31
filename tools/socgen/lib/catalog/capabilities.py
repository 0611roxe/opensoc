import copy

import socgen.lib.catalog.catalog_implementation as catalog_implementation
from socgen.lib.support import dig


def provider_composition(instances, entries):
    if any(
        dig(
            catalog_implementation.contract(entries[instance["type"]]),
            "adapter_contract",
            "composition",
        )
        == "extended"
        for instance in list(instances.values())
    ):
        return "mixed"
    return "basic"


def direct_target(*, entry, protocol, clock_domain, fabric_data_width, target_id_width):
    supported_widths = dig(entry, "interface", "data_widths")
    if fabric_data_width in supported_widths:
        data_width = fabric_data_width
    else:
        data_width = dig(entry, "interface", "default_data_width")
    if protocol == "axi4":
        id_width = max([dig(entry, "interface", "default_id_width"), target_id_width])
    else:
        id_width = 0
    return {
        "protocol": protocol,
        "data_width": data_width,
        "id_width": id_width,
        "clock_domain": clock_domain,
        "provider_class": dig(
            catalog_implementation.contract(entry), "adapter_contract", "provider_class"
        ),
        "cdc": clock_domain != "fabric",
    }


def region_attributes(entry):
    return copy.deepcopy(entry["region"])
