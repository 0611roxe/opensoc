"""Shared ordering for project ports, domain resets and simulation contracts."""


def ordered_domains(domains: dict[str, dict]) -> list[tuple[str, dict]]:
    return sorted(domains.items(), key=lambda pair: (pair[0] != "fabric", pair[0]))
