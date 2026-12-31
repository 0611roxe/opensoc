from dataclasses import dataclass, field

from socgen.lib.contracts import fragment_contract
from socgen.lib.providers.fragment import FragmentBase


@dataclass(frozen=True, kw_only=True)
class Fragment(FragmentBase):
    initiator_endpoints: list[dict] = field(default_factory=list)

    ENDPOINT_FIELDS = FragmentBase.ENDPOINT_FIELDS + ("initiator_endpoints",)

    def validate_payload(self) -> None:
        super().validate_payload()
        fragment_contract.validate_initiator_endpoints(self.initiator_endpoints)
