from collections import defaultdict

import socgen.lib.diagnostics as diagnostics
from socgen.lib.support import dig, has_value, items, sorted_entries, stringify


def validate(*, project, enabled_entries, profile):
    roles = role_instances(enabled_entries)
    for role, contract in items(profile["required_roles"]):
        count = len(roles.get(role, []))
        if contract["min"] <= count <= contract["max"]:
            continue
        fail_profile(
            f"{stringify(profile.get('name'))} requires {stringify(contract.get('min'))}..{stringify(contract.get('max'))} {stringify(contract.get('label'))} instances"
        )
    constraints = profile["constraints"]
    peripherals = project["peripherals"]
    controllers = roles.get("interrupt_controller", [])
    consoles = roles.get("console_uart", [])
    timers = roles.get("timer_software_interrupt", [])
    for name in controllers:
        protocol = peripherals[name]["protocol"]
        if protocol in constraints["controller_protocols"]:
            continue
        fail_profile(
            f"{stringify(profile.get('name'))} interrupt controller requires {stringify(' or '.join(map(stringify, constraints.get('controller_protocols'))).upper())}"
        )
    if constraints["console_interrupt_route"] == "plic_source":
        missing = [name for name in consoles if dig(peripherals, name, "irq", "mode") == "none"]
        if missing:
            fail_profile(
                f"{stringify(profile.get('name'))} UART requires a PLIC source: {stringify(','.join(map(stringify, missing)))}",
                code="SOCGEN-E421",
            )
    if len(controllers) == 1:
        controller = peripherals[controllers[0]]
    else:
        controller = None
    if controller and constraints["require_controller_source_capacity"]:
        source_count = controller["parameters"].get("source_count", 511)
        required = sum(
            dig(entry, "interrupts", "count")
            if dig(entry, "interrupts", "role") == "plic_source"
            else 0
            for (_name, entry) in items(enabled_entries)
        )
        if source_count < required:
            fail_profile(
                f"{stringify(profile.get('name'))} interrupt controller source_count is too small",
                code="SOCGEN-E421",
            )
    hart_count = dig(project, "cpu", "parameters", "hart_count") or 1
    if has_value(constraints["require_timer_hart_match"]):
        for name in timers:
            timer_harts = peripherals[name]["parameters"].get("hart_count", 1)
            if timer_harts != hart_count:
                fail_profile(
                    "timer/software interrupt provider hart_count does not match CPU",
                    code="SOCGEN-E421",
                )
    if controller and constraints["require_controller_target_capacity"]:
        target_count = controller["parameters"].get("target_count", 1)
        if target_count < hart_count:
            fail_profile(
                "interrupt controller target_count is smaller than CPU hart_count",
                code="SOCGEN-E421",
            )
    return resolve_roles(roles, profile)


def resolve_roles(roles, profile):

    def build_role(role):
        names = sorted_entries(roles[role])
        resolved = {"instances": names}
        mode = dig(profile, "required_roles", role, "resolution") or "none"
        if mode == "primary" and bool(names):
            resolved["primary"] = names[0]
        if mode == "instance" and bool(names):
            resolved["instance"] = names[0]
        return [role, resolved]

    return dict(build_role(role) for role in sorted(roles))


def role_instances(enabled_entries):
    roles = defaultdict(list)
    for name, entry in items(enabled_entries):
        for role in entry["system_roles"]:
            roles[role].append(name)
    return roles


def fail_profile(message, *, code="SOCGEN-E422"):
    raise diagnostics.Error(
        message,
        code=code,
        context="platform profile validation",
        hint="enable compatible UART, PLIC and CLINT instances or select another platform profile",
    )
