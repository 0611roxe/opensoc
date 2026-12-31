"""Generate the firmware device table and self-test registry from one ordered device list."""

import re
from dataclasses import dataclass

NONE = 0xFFFFFFFF
WRITABLE = 1
PRIMARY_CONSOLE = 2
MEMORY = 4
FIRST_STAGE = 0x52001000


def macro_name(value: str) -> str:
    return re.sub("[^A-Z0-9_]", "_", value.upper())


def index_literal(value: int) -> str:
    return "UINT32_MAX" if value == NONE else f"{value}u"


@dataclass(frozen=True)
class Device:
    index: int
    name: str
    provider: str
    provider_id: int
    base: int
    size: int
    irq: int
    flags: int
    parameter0: int
    parameter1: int

    def initializer(self) -> str:
        return (
            f'  {{ "{self.name}", {self.provider_id}u, (uintptr_t)UINT32_C(0x{self.base:08X}), '
            f"UINT32_C(0x{self.size:08X}), {index_literal(self.irq)}, {self.flags}u, "
            f"{self.parameter0}u, {self.parameter1}u }}"
        )


def devices(bindings: list[dict], primary_uart: str) -> list[Device]:
    result = []
    for index, instance in enumerate(bindings):
        binding = instance["software"]
        provider = binding["provider"]
        params = instance.get("parameters", {})
        flags = 0
        if provider != "soc_info" and not params.get("read_only", False):
            flags |= WRITABLE
        if instance["name"] == primary_uart:
            flags |= PRIMARY_CONSOLE
        if provider == "generic_memory":
            flags |= MEMORY
        param0 = param1 = 0
        if provider == "riscv_plic":
            param0 = params.get("source_count", 0)
            param1 = params.get("target_count", 0)
        elif provider == "riscv_clint":
            param0 = params.get("hart_count", 0)
        sources = instance.get("irq_sources", [])
        result.append(
            Device(
                index,
                instance["name"],
                provider,
                binding["id"],
                instance["base"],
                instance["size"],
                sources[0] if sources else NONE,
                flags,
                param0,
                param1,
            )
        )
    return result


@dataclass(frozen=True)
class SelfTest:
    name: str
    kind: str
    device: int = NONE
    auxiliary: int = NONE

    def initializer(self, stage: int) -> str:
        return (
            f'  {{ "{self.name}", {self.kind}, {index_literal(self.device)}, '
            f"{index_literal(self.auxiliary)}, UINT32_C(0x{stage:08X}) }}"
        )


def selftests(entries: list[Device], resolution: dict) -> list[SelfTest]:
    indices = {device.name: device.index for device in entries}
    kinds = {
        "generic_memory": "MEMORY_RW",
        "uart": "UART_BASIC",
        "generic_register": "REGISTER_RW",
        "soc_info": "SOC_INFO",
    }
    tests = []
    for device in entries:
        if device.provider == "generic_memory" and not device.flags & WRITABLE:
            continue
        kind = kinds.get(device.provider)
        if kind:
            tests.append(
                SelfTest(f"{device.name}.{kind.lower()}", f"SOCGEN_TEST_{kind}", device.index)
            )
    roles = resolution["system_roles"]
    uart = indices[roles["console_uart"]["primary"]]
    plic = indices[roles["interrupt_controller"]["instance"]]
    timer = indices[roles["timer_software_interrupt"]["instance"]]
    tests.extend(
        [
            SelfTest("system.plic_uart_irq", "SOCGEN_TEST_PLIC_UART_IRQ", plic, uart),
            SelfTest("system.clint_software_irq", "SOCGEN_TEST_CLINT_SOFTWARE_IRQ", timer),
            SelfTest("system.clint_timer_irq", "SOCGEN_TEST_CLINT_TIMER_IRQ", timer),
        ]
    )
    if (resolution.get("master_instance") or {}).get(
        "error_response"
    ) == "precise_load_access_fault":
        tests.append(SelfTest("system.unmapped_fault", "SOCGEN_TEST_UNMAPPED_FAULT"))
    return tests


def devices_header(entries: list[Device]) -> str:
    macros = "\n".join(
        f"#define SOCGEN_DEVICE_{macro_name(d.name)}_INDEX {d.index}u" for d in entries
    )
    return f"""/* Generated software-provider instance table. Do not edit. */
#ifndef SOCGEN_DEVICES_H
#define SOCGEN_DEVICES_H
#include <stdint.h>
#include "socgen_driver.h"
#define SOCGEN_DEVICE_COUNT {len(entries)}u
{macros}
extern const struct socgen_device socgen_devices[SOCGEN_DEVICE_COUNT];
extern const uint32_t socgen_device_count;
#endif
"""


def devices_source(entries: list[Device]) -> str:
    rows = ",\n".join(entry.initializer() for entry in entries)
    return f"""/* Generated software-provider instance table. Do not edit. */
#include "socgen_devices.h"
const struct socgen_device socgen_devices[SOCGEN_DEVICE_COUNT] = {{
{rows}
}};
const uint32_t socgen_device_count = SOCGEN_DEVICE_COUNT;
"""


def registry_source(tests: list[SelfTest]) -> str:
    rows = ",\n".join(test.initializer(FIRST_STAGE + index) for index, test in enumerate(tests))
    return f"""/* Generated software-provider self-test registry. Do not edit. */
#include "socgen_test_registry.h"
const struct socgen_test_case socgen_tests[] = {{
{rows}
}};
const uint32_t socgen_test_count = {len(tests)}u;
"""


def registry_header() -> str:
    return """/* Generated software-provider self-test registry. Do not edit. */
#ifndef SOCGEN_TEST_REGISTRY_H
#define SOCGEN_TEST_REGISTRY_H
#include <stdint.h>
#include "socgen_driver.h"
extern const struct socgen_test_case socgen_tests[];
extern const uint32_t socgen_test_count;
#endif
"""
