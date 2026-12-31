from dataclasses import dataclass, field

from socgen.lib.contracts import fragment_contract
from socgen.lib.providers.fragment import FragmentBase
from socgen.lib.support import stringify


@dataclass(frozen=True, kw_only=True)
class Fragment(FragmentBase):
    top_suffix: str
    master_signal: str
    ports: list[str] = field(default_factory=list)

    LABEL = "master fragment"
    SIGNAL_FIELDS = ("top_suffix", "master_signal")
    TEXT_FIELDS = FragmentBase.TEXT_FIELDS + ("ports",)

    def __post_init__(self) -> None:
        for name in self.SIGNAL_FIELDS:
            value = stringify(getattr(self, name))
            fragment_contract.validate_identifier(value, f"{self.LABEL} {name}", rtl=True)
            object.__setattr__(self, name, value)
        super().__post_init__()

    def validate_payload(self) -> None:
        super().validate_payload()
        fragment_contract.validate_text_array(self.ports, "ports")
