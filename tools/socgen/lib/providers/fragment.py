"""Shared immutable payload and provider identity for RTL fragments."""

from dataclasses import dataclass, field, replace
from typing import ClassVar

from socgen.lib.contracts import fragment_contract
from socgen.lib.support import freeze


@dataclass(frozen=True, kw_only=True)
class FragmentBase:
    fragment_abi: int | None = None
    adapter: str | None = None
    adapter_abi: int | None = None
    instance_name: str | None = None
    provider_type: str | None = None
    provider_variant: str | None = None

    bus_endpoints: list[dict] = field(default_factory=list)
    external_ports: list[dict] = field(default_factory=list)
    interrupt_inputs: list[dict] = field(default_factory=list)
    interrupt_outputs: list[dict] = field(default_factory=list)
    sideband_endpoints: list[dict] = field(default_factory=list)
    required_connections: list[dict] = field(default_factory=list)
    optional_connections: list[dict] = field(default_factory=list)
    declarations: list[str] = field(default_factory=list)
    instances: list[str] = field(default_factory=list)
    design_sources: list[str] = field(default_factory=list)
    simulation_sources: list[str] = field(default_factory=list)

    LABEL: ClassVar[str] = "fragment"
    IDENTITY_FIELDS: ClassVar = (
        "fragment_abi",
        "adapter",
        "adapter_abi",
        "instance_name",
        "provider_type",
        "provider_variant",
    )
    ENDPOINT_FIELDS: ClassVar = (
        "bus_endpoints",
        "external_ports",
        "interrupt_inputs",
        "interrupt_outputs",
        "sideband_endpoints",
        "required_connections",
        "optional_connections",
    )
    TEXT_FIELDS: ClassVar = ("declarations", "instances", "design_sources", "simulation_sources")
    SIGNAL_FIELDS: ClassVar = ()

    def __post_init__(self) -> None:
        fragment_contract.validate_identity(self.identity, allow_unbound=True)
        for name in self.ENDPOINT_FIELDS + self.TEXT_FIELDS:
            value = getattr(self, name)
            if not isinstance(value, list):
                raise ValueError(f"{self.LABEL} {name} must be an array")
            object.__setattr__(self, name, freeze(value))
        self.validate_payload()

    @property
    def identity(self) -> dict:
        return freeze({name: getattr(self, name) for name in self.IDENTITY_FIELDS})

    def bound_ok(self) -> bool:
        return self.adapter is not None

    def bind(self, *, binding: dict, instance: dict):
        if self.bound_ok():
            raise ValueError(f"{self.LABEL} is already bound")
        return replace(self, **fragment_contract.bind_identity(binding=binding, instance=instance))

    def to_dict(self) -> dict:
        names = self.SIGNAL_FIELDS + self.ENDPOINT_FIELDS + self.TEXT_FIELDS
        payload = {name: getattr(self, name) for name in names}
        return freeze(
            fragment_contract.canonicalize_hash(
                self.identity, payload, endpoint_fields=self.ENDPOINT_FIELDS
            )
        )

    def fingerprint(self) -> str:
        return fragment_contract.fingerprint(self.to_dict())

    def validate_payload(self) -> None:
        fragment_contract.validate_bus_endpoints(self.bus_endpoints)
        fragment_contract.validate_external_ports(self.external_ports)
        fragment_contract.validate_interrupt_endpoints(self.interrupt_inputs, "interrupt_inputs")
        fragment_contract.validate_interrupt_endpoints(self.interrupt_outputs, "interrupt_outputs")
        fragment_contract.validate_sideband_endpoints(self.sideband_endpoints)
        fragment_contract.validate_connections(self.required_connections, "required_connections")
        fragment_contract.validate_connections(self.optional_connections, "optional_connections")
        fragment_contract.validate_text_array(self.declarations, "declarations")
        fragment_contract.validate_text_array(self.instances, "instances")
        fragment_contract.validate_sources(self.design_sources, "design_sources")
        fragment_contract.validate_sources(self.simulation_sources, "simulation_sources")
