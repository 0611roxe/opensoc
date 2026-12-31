import copy

import socgen.lib.contracts.fragment_contract as fragment_contract
from socgen.lib.support import (
    difference,
    filtered,
    freeze,
    immutable_model,
    lookup,
    stringify,
)


@immutable_model
class Fragment:
    IDENTITY_FIELDS = [
        "fragment_abi",
        "adapter",
        "adapter_abi",
        "instance_name",
        "provider_type",
        "provider_variant",
    ]
    FIELDS = [
        "bus_endpoints",
        "declarations",
        "instances",
        "external_ports",
        "interrupt_inputs",
        "interrupt_outputs",
        "initiator_endpoints",
        "sideband_endpoints",
        "design_sources",
        "simulation_sources",
        "required_connections",
        "optional_connections",
    ]

    def __init__(self, **values_):
        identity_values = filtered(
            values_, lambda key, _value: stringify(key) in Fragment.IDENTITY_FIELDS
        )
        payload_values = filtered(
            values_, lambda key, _value: stringify(key) not in Fragment.IDENTITY_FIELDS
        )
        unknown = difference(list(payload_values.keys()), Fragment.FIELDS)
        if unknown:
            raise ValueError(
                f"unknown fragment fields: {stringify(','.join(map(stringify, unknown)))}"
            )
        self.identity = {
            field: lookup(identity_values, field) or lookup(identity_values, field)
            for field in Fragment.IDENTITY_FIELDS
        }
        fragment_contract.validate_identity(self.identity, allow_unbound=True)
        for field in Fragment.FIELDS:
            value = payload_values.get(field, [])
            if not isinstance(value, list):
                raise ValueError(f"fragment {field} must be an array")
            setattr(self, field, freeze(self.deep_copy(value)))
        self.validate_payload()
        self.identity = freeze(self.identity)

    def bound_ok(self):
        return self.identity["adapter"] is not None

    def bind(self, *, binding, instance):
        if self.bound_ok():
            raise ValueError("fragment is already bound")
        return type(self)(
            **{field: getattr(self, field) for field in Fragment.FIELDS},
            **fragment_contract.bind_identity(binding=binding, instance=instance),
        )

    def to_dict(self):
        payload = {stringify(field): getattr(self, field) for field in Fragment.FIELDS}
        value = fragment_contract.canonicalize_hash(
            self.identity,
            payload,
            endpoint_fields=[
                "bus_endpoints",
                "external_ports",
                "interrupt_inputs",
                "interrupt_outputs",
                "initiator_endpoints",
                "sideband_endpoints",
                "required_connections",
                "optional_connections",
            ],
        )
        return freeze(value)

    def fingerprint(self):
        return fragment_contract.fingerprint(self.to_dict())

    def validate_payload(self):
        fragment_contract.validate_bus_endpoints(self.bus_endpoints)
        fragment_contract.validate_text_array(self.declarations, "declarations")
        fragment_contract.validate_text_array(self.instances, "instances")
        fragment_contract.validate_external_ports(self.external_ports)
        fragment_contract.validate_interrupt_endpoints(self.interrupt_inputs, "interrupt_inputs")
        fragment_contract.validate_interrupt_endpoints(self.interrupt_outputs, "interrupt_outputs")
        fragment_contract.validate_initiator_endpoints(self.initiator_endpoints)
        fragment_contract.validate_sideband_endpoints(self.sideband_endpoints)
        fragment_contract.validate_sources(self.design_sources, "design_sources")
        fragment_contract.validate_sources(self.simulation_sources, "simulation_sources")
        fragment_contract.validate_connections(self.required_connections, "required_connections")
        return fragment_contract.validate_connections(
            self.optional_connections, "optional_connections"
        )

    def deep_copy(self, value):
        return copy.deepcopy(value)
