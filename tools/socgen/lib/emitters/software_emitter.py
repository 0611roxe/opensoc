import re

import socgen.lib.catalog.software_provider_registry as software_provider_registry
import socgen.lib.contracts.simulation_contract as simulation_contract
from socgen.lib.support import (
    difference,
    dig,
    filtered,
    flat_map_values,
    group_by,
    has_value,
    inspect_value,
    intersection,
    items,
    lookup,
    parse_int,
    replace_text,
    sorted_entries,
    stringify,
    union,
    unique,
    yaml_text,
)


class Error(Exception):
    pass


WORKLOAD_IDS = {"custom": 0, "register_only": 1}


def emit(resolved_ir):
    try:
        name = resolved_ir["config"]
        outputs = {
            f"{name}.h": main_header(resolved_ir),
            f"{name}_irq.h": irq_header(resolved_ir),
            f"{name}_memory.ldh": linker_fragment(resolved_ir),
            f"{name}_linker.ld": linker_script(resolved_ir),
            f"{name}.dtsi": device_tree(resolved_ir),
        }
        if resolved_ir["configuration_abi"]:
            outputs[f"{name}_ocn_cfg.h"] = cfg_driver_header(resolved_ir)
            outputs[f"{name}_ocn_cfg.c"] = cfg_driver_source(resolved_ir)
        if dig(resolved_ir, "source_contract", "project_resolution", "project_schema") == 2:
            outputs.update(
                {
                    "socgen_platform.h": platform_header(resolved_ir),
                    "socgen_info.h": info_header(resolved_ir),
                    "socgen_irqs.h": irq_header(resolved_ir),
                    "socgen_linker.ld": linker_script(resolved_ir),
                    "socgen_devices.h": devices_header(resolved_ir),
                    "socgen_devices.c": devices_source(resolved_ir),
                    "socgen_test_registry.h": test_registry_header(),
                    "socgen_test_registry.c": test_registry_source(resolved_ir),
                    "build_contract.yaml": replace_text(
                        yaml_text(build_contract(resolved_ir)), re.compile("\\A---\\s*\\n"), "", 1
                    ),
                    "simulation_contract.yaml": replace_text(
                        yaml_text(simulation_contract.build(resolved_ir)),
                        re.compile("\\A---\\s*\\n"),
                        "",
                        1,
                    ),
                }
            )
        return outputs
    except KeyError as error:
        raise Error(f"resolved IR missing {stringify(error.args[0])}")
    except simulation_contract.Error as error:
        raise Error(f"simulation contract failed: {error}")


def info_header(ir):
    identity = dig(ir, "source_contract", "project_resolution", "system_identity")
    if not isinstance(identity, dict):
        raise Error("resolved IR has no system identity contract")
    return f'''/* Generated read-only SoC identity contract. Do not edit. */
#ifndef SOCGEN_INFO_H
#define SOCGEN_INFO_H
#include <stdint.h>
#define SOCGEN_EXPECTED_CHIP_ID UINT32_C(0x{stringify("%08X" % (identity["chip_id"],))})
#define SOCGEN_EXPECTED_SOC_VERSION UINT32_C(0x{stringify("%08X" % (identity["soc_version"],))})
#define SOCGEN_EXPECTED_CONFIG_HASH_LO UINT32_C(0x{stringify("%08X" % (identity["config_hash_lo"],))})
#define SOCGEN_EXPECTED_CONFIG_HASH_HI UINT32_C(0x{stringify("%08X" % (identity["config_hash_hi"],))})
#define SOCGEN_EXPECTED_BOOT_ADDR_LO UINT32_C(0x{stringify("%08X" % (identity["boot_addr_lo"],))})
#define SOCGEN_EXPECTED_BOOT_ADDR_HI UINT32_C(0x{stringify("%08X" % (identity["boot_addr_hi"],))})
#define SOCGEN_CONFIG_SHA256 "{stringify(identity["config_sha256"])}"
#endif
'''


def device_tree(ir):
    irq_by_owner = group_by(ir["interrupts"], key=lambda interrupt: interrupt.get("owner", ""))
    lines = []
    lines.append("/dts-v1/;")
    lines.append("")
    lines.append("/ {")
    lines.append("  #address-cells = <1>;")
    lines.append("  #size-cells = <1>;")
    lines.append("")
    lines.append("  socgen_bus: socgen-bus {")
    lines.append('    compatible = "simple-bus";')
    lines.append("    #address-cells = <1>;")
    lines.append("    #size-cells = <1>;")
    lines.append("    ranges;")
    for region in sorted_entries(ir["regions"], key=lambda region: region["index"]):
        name = dts_name(region["name"])
        start_address = region["start"]
        size = difference(region["end"], start_address)
        lines.append("")
        lines.append("    %s@%x {" % (name, start_address))
        lines.append('      compatible = "opensoc,generated-region";')
        lines.append("      reg = <0x%08x 0x%08x>;" % (start_address, size))
        lines.append("      socgen,region-index = <%d>;" % (region["index"],))
        lines.append("      socgen,target-index = <%d>;" % (region["target_index"],))
        kind = region.get("attributes", {}).get("kind", "mmio")
        lines.append(f'      socgen,kind = "{stringify(kind)}";')
        alias_of = region.get("attributes", {}).get("alias_of")
        if has_value(alias_of):
            lines.append(f'      socgen,alias-of = "{stringify(alias_of)}";')
        sources = [interrupt["source"] for interrupt in irq_by_owner.get(region["name"], [])]
        if sources:
            lines.append(
                f"      socgen,irq-sources = <{stringify(' '.join(map(stringify, sources)))}>;"
            )
        lines.append('      status = "okay";')
        lines.append("    };")
    lines.append("  };")
    lines.append("};")
    return "\n".join(map(stringify, lines)) + "\n"


def main_header(ir):
    name = ir["config"]
    fabric = ir["fabric"]
    lines = []
    lines.append("/* Generated by tools/socgen/socgen.py. Do not edit. */")
    lines.append(f"#ifndef SOCGEN_{stringify(name.upper())}_H")
    lines.append(f"#define SOCGEN_{stringify(name.upper())}_H")
    lines.append(f"#define SOCGEN_SCHEMA {stringify(ir['config_schema'])}u")
    lines.append(f"#define SOCGEN_NUM_MASTERS {len(ir['masters'])}u")
    lines.append(f"#define SOCGEN_NUM_TARGETS {len(ir['targets'])}u")
    lines.append(f"#define SOCGEN_NUM_REGIONS {len(ir['regions'])}u")
    lines.append("#define SOCGEN_ACL_WORDS ((SOCGEN_NUM_REGIONS + 31u) / 32u)")
    lines.append(f"#define SOCGEN_FABRIC_DATA_WIDTH {fabric['data_width']}u")
    lines.append(f"#define SOCGEN_LOCAL_ID_WIDTH {stringify(fabric['local_id_width'])}u")
    lines.append(f"#define SOCGEN_TARGET_ID_WIDTH {stringify(fabric['target_id_width'])}u")
    for master in ir["masters"]:
        lines.append(
            "#define SOCGEN_MASTER_%s_INDEX %du" % (macro_name(master["name"]), master["index"])
        )
    for target in ir["targets"]:
        lines.append(
            "#define SOCGEN_TARGET_%s_INDEX %du" % (macro_name(target["name"]), target["index"])
        )
    management = ir["features"].get("runtime_config", {"enabled": False})
    if has_value(management.get("enabled", False)):
        lines.append("#define SOCGEN_OCN_CFG_BASE 0x%08Xu" % (management["base_address"],))
        lines.append(
            "#define SOCGEN_OCN_CFG_BOOT_REGION_MASK 0x%08Xu"
            % (management.get("boot_region_mask", 0),)
        )
        lines.append(
            "#define SOCGEN_OCN_CFG_RESET_FABRIC_ENABLE %du"
            % (1 if has_value(management.get("reset_fabric_enable", False)) else 0,)
        )
    if ir["configuration_abi"]:
        lines.extend(abi_macros(ir["configuration_abi"]))
    for region in ir["regions"]:
        macro = macro_name(region["name"])
        lines.append("#define SOCGEN_REGION_%s_START 0x%08Xu" % (macro, region["start"]))
        lines.append("#define SOCGEN_REGION_%s_END 0x%08Xu" % (macro, region["end"]))
        lines.append("#define SOCGEN_REGION_%s_INDEX %du" % (macro, region["index"]))
    for interrupt in ir["interrupts"]:
        lines.append(
            "#define SOCGEN_IRQ_%s %du" % (macro_name(interrupt["name"]), interrupt["source"])
        )
    lines.append("#endif")
    return "\n".join(map(stringify, lines)) + "\n"


def platform_header(ir):
    resolution = dig(ir, "source_contract", "project_resolution") or {}
    roles = resolution["system_roles"]
    instances = {instance["name"]: instance for instance in resolution["instances"]}
    memories = resolution["memories"]
    (boot_name, boot) = next(
        ((_name, memory) for (_name, memory) in items(memories) if memory["role"] == "boot"), None
    )
    (data_name, data) = sorted_entries(
        filtered(memories, lambda _name, memory: memory["role"] == "data"),
        key=lambda element: lookup(element, 0),
    )[0]
    uart_name = dig(roles, "console_uart", "primary")
    plic_name = dig(roles, "interrupt_controller", "instance")
    clint_name = dig(roles, "timer_software_interrupt", "instance")
    uart = instances[uart_name]
    plic = instances[plic_name]
    clint = instances[clint_name]
    irq = next(
        (interrupt for interrupt in ir["interrupts"] if interrupt.get("owner", "") == uart_name),
        None,
    )
    mailbox = resolution["software_contract"]["pass_mailbox"]
    mailbox_region = simulation_contract.mailbox_region(ir, mailbox)
    workload = resolution["software_contract"].get("workload", "custom")
    stress_iterations = resolution["software_contract"].get("stress_iterations", 0)
    stress_seed = resolution["software_contract"].get("stress_seed", 1)
    error_response = dig(resolution, "master_instance", "error_response")
    error_modes = ["precise_load_access_fault", "recoverable_bus_error", "fail_closed"]
    if error_response not in error_modes:
        raise Error(f"unsupported Core error response capability {inspect_value(error_response)}")
    precise_load_fault = error_response == "precise_load_access_fault"
    data_region = next((region for region in ir["regions"] if region["name"] == data_name), None)
    if has_value(data_region):
        data_base = data_region["start"]
    else:
        data_base = fixed_address(data, f"data memory {stringify(data_name)}")
    boot_base = fixed_address(boot, f"boot memory {stringify(boot_name)}")
    unmapped = unmapped_probe_address(ir["regions"], dig(ir, "fabric", "address_width"))

    def build_instance_macro(instance):
        macro = macro_name(instance["name"])
        region = next((entry for entry in ir["regions"] if entry["name"] == instance["name"]), None)
        if not has_value(region):
            return []
        interrupt = next(
            (entry for entry in ir["interrupts"] if entry.get("owner", "") == instance["name"]),
            None,
        )
        values_ = [
            "#define SOCGEN_%s_BASE UINT32_C(0x%08X)" % (macro, region["start"]),
            "#define SOCGEN_%s_SIZE UINT32_C(0x%08X)"
            % (macro, difference(region["end"], region["start"])),
        ]
        if has_value(interrupt):
            values_.append("#define SOCGEN_%s_IRQ %du" % (macro, interrupt["source"]))
        return values_

    instance_macros = flat_map_values(
        build_instance_macro(instance)
        for instance in sorted(instances.values(), key=lambda instance: instance["name"])
    )
    lines = [
        "/* Generated project software ABI. Do not edit. */",
        "#ifndef SOCGEN_PLATFORM_H",
        "#define SOCGEN_PLATFORM_H",
        "#include <stdint.h>",
        "#define SOCGEN_BOOT_MEMORY_BASE UINT32_C(0x%08X)" % (boot_base,),
        "#define SOCGEN_BOOT_MEMORY_SIZE UINT32_C(0x%08X)" % (boot["size"],),
        "#define SOCGEN_DATA_MEMORY_BASE UINT32_C(0x%08X)" % (data_base,),
        "#define SOCGEN_DATA_MEMORY_SIZE UINT32_C(0x%08X)" % (data["size"],),
        "#define SOCGEN_CONSOLE_UART_BASE UINT32_C(0x%08X)" % (uart["base"],),
        "#define SOCGEN_CONSOLE_UART_IRQ %du" % (irq["source"],),
        "#define SOCGEN_PLIC_BASE UINT32_C(0x%08X)" % (plic["base"],),
        "#define SOCGEN_PLIC_SOURCE_COUNT %du" % (dig(plic, "parameters", "source_count"),),
        "#define SOCGEN_PLIC_TARGET_COUNT %du" % (dig(plic, "parameters", "target_count"),),
        "#define SOCGEN_PLIC_MACHINE_CONTEXT 0u",
        "#define SOCGEN_CLINT_BASE UINT32_C(0x%08X)" % (clint["base"],),
        "#define SOCGEN_CLINT_HART_COUNT %du" % (dig(clint, "parameters", "hart_count"),),
        "#define SOCGEN_PASS_MAILBOX_ADDRESS UINT32_C(0x%08X)"
        % (mailbox_region["start"] + mailbox["offset"],),
        "#define SOCGEN_PASS_MAILBOX_VALUE UINT32_C(0x%08X)" % (mailbox["value"],),
        "#define SOCGEN_FAIL_MAILBOX_VALUE UINT32_C(0x%08X)" % (mailbox["fail_value"],),
        "#define SOCGEN_WORKLOAD_CUSTOM 0u",
        "#define SOCGEN_WORKLOAD_REGISTER_ONLY 1u",
        "#define SOCGEN_WORKLOAD_ID %du" % (WORKLOAD_IDS[workload],),
        "#define SOCGEN_STRESS_ITERATIONS %du" % (stress_iterations,),
        "#define SOCGEN_STRESS_SEED UINT32_C(0x%08X)" % (stress_seed,),
        "#define SOCGEN_PRECISE_LOAD_ACCESS_FAULT %du"
        % (1 if has_value(precise_load_fault) else 0,),
        "#define SOCGEN_RECOVERABLE_BUS_ERROR %du"
        % (1 if error_response == "recoverable_bus_error" else 0,),
        "#define SOCGEN_FAIL_CLOSED_BUS_ERROR %du" % (1 if error_response == "fail_closed" else 0,),
        "#define SOCGEN_UNMAPPED_PROBE_ADDRESS UINT32_C(0x%08X)" % (unmapped,),
        *instance_macros,
        "#endif",
    ]
    return "\n".join(map(stringify, lines)) + "\n"


def irq_header(ir):
    name = ir["config"]
    interrupts = ir["interrupts"]
    lines = []
    lines.append("/* Generated by tools/socgen/socgen.py. Do not edit. */")
    lines.append(f"#ifndef SOCGEN_{stringify(name.upper())}_IRQ_H")
    lines.append(f"#define SOCGEN_{stringify(name.upper())}_IRQ_H")
    lines.append("typedef enum {")
    if not interrupts:
        lines.append(f"  SOCGEN_{stringify(name.upper())}_IRQ_NONE = 0u")
    else:
        for index, interrupt in enumerate(interrupts):
            if index == len(interrupts) - 1:
                suffix = ""
            else:
                suffix = ","
            lines.append(
                "  SOCGEN_%s_IRQ_%s = %du%s"
                % (name.upper(), macro_name(interrupt["name"]), interrupt["source"], suffix)
            )
    lines.append(f"}} socgen_{name}_irq_t;")
    lines.append("#endif")
    return "\n".join(map(stringify, lines)) + "\n"


def linker_fragment(ir):
    (image_base, region) = image_region(ir)
    lines = []
    lines.append("/* Generated by tools/socgen/socgen.py. Do not edit. */")
    lines.append("MEMORY")
    lines.append("{")
    window_size = difference(region["end"], region["start"])
    implemented_size = region.get("implementation", {}).get("implemented_size", window_size)
    lines.append(
        "  SOCGEN_IMAGE (rwx) : ORIGIN = 0x%08X, LENGTH = 0x%08X"
        % (region["start"], implemented_size)
    )
    lines.append("}")
    lines.append("PROVIDE(__socgen_image_base = 0x%08X);" % (image_base,))
    for entry in ir["regions"]:
        symbol = macro_name(entry["name"])
        lines.append("PROVIDE(SOCGEN_REGION_%s_START = 0x%08X);" % (symbol, entry["start"]))
        lines.append("PROVIDE(SOCGEN_REGION_%s_END = 0x%08X);" % (symbol, entry["end"]))
    return "\n".join(map(stringify, lines)) + "\n"


def linker_script(ir):
    (image_base, region) = image_region(ir)
    window_size = difference(region["end"], region["start"])
    implemented_size = region.get("implementation", {}).get("implemented_size", window_size)
    return f"""/* Generated by tools/socgen/socgen.py. Do not edit. */
OUTPUT_ARCH(riscv)
ENTRY(_start)

MEMORY
{{
  SOCGEN_IMAGE (rwx) : ORIGIN = 0x{stringify("%08X" % (region["start"],))}, LENGTH = 0x{stringify("%08X" % (implemented_size,))}
}}

PROVIDE(__socgen_image_base = 0x{stringify("%08X" % (image_base,))});
SECTIONS
{{
  . = __socgen_image_base;
  .text : ALIGN(4) {{ KEEP(*(.text.start)) KEEP(*(.text.trap)) *(.text*) *(.rodata*) }} > SOCGEN_IMAGE
  .data : ALIGN(8) {{ *(.sdata*) *(.data*) }} > SOCGEN_IMAGE
  .bss (NOLOAD) : ALIGN(8) {{
    PROVIDE(__bss_start = .);
    *(.sbss*) *(.bss*) *(COMMON)
    . = ALIGN(8);
    PROVIDE(__bss_end = .);
  }} > SOCGEN_IMAGE
  . = ORIGIN(SOCGEN_IMAGE) + LENGTH(SOCGEN_IMAGE);
  PROVIDE(__stack_top = .);
}}
"""


def image_region(ir):
    image_base = integer(ir["software"]["image_base"], "software.image_base")
    region = next(
        (
            entry
            for entry in ir["regions"]
            if image_base >= entry["start"] and image_base < entry["end"]
        ),
        None,
    )
    if not has_value(region):
        raise Error("software.image_base 0x%08x is outside all regions" % (image_base,))
    return [image_base, region]


def build_contract(ir):
    resolution = ir["source_contract"]["project_resolution"]
    software = resolution["software_contract"]
    memories = resolution["memories"]
    (boot_name, boot) = next(
        ((_name, memory) for (_name, memory) in items(memories) if memory["role"] == "boot"), None
    )
    boot_base = fixed_address(boot, f"boot memory {stringify(boot_name)}")
    profile = software.get("profile", "custom")
    instances = resolution["instances"]
    bindings = software_provider_registry.resolve(instances)
    provider_sources = sorted(
        unique(flat_map_values(instance["software"]["sources"] for instance in bindings))
    )
    provider_headers = sorted(
        unique(flat_map_values(instance["software"]["headers"] for instance in bindings))
    )
    sources = software["sources"]
    generated_sources = []
    generated_headers = software.get("generated_headers", [])
    include_dirs = software.get("include_dirs", [])
    headers = software.get("headers", [])
    if profile == "baremetal_selftest":
        sources = unique([*software_provider_registry.SELFTEST_SUPPORT_SOURCES, *provider_sources])
        generated_sources = ["socgen_devices.c", "socgen_test_registry.c"]
        generated_headers = unique(
            generated_headers + ["socgen_devices.h", "socgen_info.h", "socgen_test_registry.h"]
        )
        include_dirs = unique(include_dirs + ["software/socgen/include"])
        headers = sorted(unique(headers + provider_headers))
    headers = difference(headers, [software["startup"], *sources])

    def build_instance(instance):
        binding = instance["software"]
        return {
            "instance": instance["name"],
            "type": instance["type"],
            "provider": binding["provider"],
            "abi": binding["abi"],
            "driver": binding["driver"],
            "test_adapter": binding["test_adapter"],
        }

    return {
        "schema": 1,
        "config": ir["config"],
        "project_schema": resolution["project_schema"],
        "software_profile": profile,
        "software_workload": software.get("workload", "custom"),
        "design_top": f"socgen_{ir['config']}_design_top",
        "memory_data_width": ir["fabric"]["data_width"],
        "xlen": software["xlen"],
        "march": software["march"],
        "mabi": software["mabi"],
        "startup": software["startup"],
        "sources": sources,
        "generated_sources": generated_sources,
        "generated_headers": generated_headers,
        "headers": headers,
        "include_dirs": include_dirs,
        "software_providers": [build_instance(instance) for instance in bindings],
        "image_base": software["image_base"],
        "image_limit": boot_base + boot["size"],
        "timeout_cycles": resolution["simulation_contract"]["timeout_cycles"],
        "artifacts": {
            "platform_header": "socgen_platform.h",
            "irq_header": "socgen_irqs.h",
            "linker": "socgen_linker.ld",
        },
    }


def devices(ir):
    resolution = ir["source_contract"]["project_resolution"]
    roles = resolution["system_roles"]
    primary_uart = dig(roles, "console_uart", "primary")

    def build_instance_2(instance, index):
        binding = instance["software"]
        flags = 0
        if not (
            binding["provider"] == "soc_info" or dig(instance, "parameters", "read_only") is True
        ):
            flags = union(flags, 1)
        if instance["name"] == primary_uart:
            flags = union(flags, 2)
        if binding["provider"] == "generic_memory":
            flags = union(flags, 4)
        if binding["provider"] == "riscv_plic":
            parameters = [
                dig(instance, "parameters", "source_count"),
                dig(instance, "parameters", "target_count"),
            ]
        elif binding["provider"] == "riscv_clint":
            parameters = [dig(instance, "parameters", "hart_count"), 0]
        else:
            parameters = [0, 0]
        return {
            "index": index,
            "name": instance["name"],
            "type": instance["type"],
            "provider": binding["provider"],
            "provider_id": binding["id"],
            "base": instance["base"],
            "size": instance["size"],
            "irq": (instance.get("irq_sources") or [4294967295])[0],
            "flags": flags,
            "parameter0": parameters[0] or 0,
            "parameter1": parameters[1] or 0,
        }

    return [
        build_instance_2(instance, index)
        for index, instance in enumerate(
            software_provider_registry.resolve(resolution["instances"])
        )
    ]


def devices_header(ir):
    entries = devices(ir)
    macros = [
        f"#define SOCGEN_DEVICE_{stringify(macro_name(entry['name']))}_INDEX {entry['index']}u"
        for entry in entries
    ]
    return """/* Generated software-provider instance table. Do not edit. */
#ifndef SOCGEN_DEVICES_H
#define SOCGEN_DEVICES_H
#include <stdint.h>
#include "socgen_driver.h"
#define SOCGEN_DEVICE_COUNT {}u
{}
extern const struct socgen_device socgen_devices[SOCGEN_DEVICE_COUNT];
extern const uint32_t socgen_device_count;
#endif
""".format(str(len(entries)), stringify("\n".join(map(stringify, macros))))


def devices_source(ir):
    entries = devices(ir)

    def build_row(entry):
        if entry["irq"] == 4294967295:
            irq = "UINT32_MAX"
        else:
            irq = f"{stringify(entry['irq'])}u"
        return (
            '  { "%s", %du, (uintptr_t)UINT32_C(0x%08X), UINT32_C(0x%08X), %s, %du, %du, %du }'
            % (
                entry["name"],
                entry["provider_id"],
                entry["base"],
                entry["size"],
                irq,
                entry["flags"],
                entry["parameter0"],
                entry["parameter1"],
            )
        )

    rows = [build_row(entry) for entry in entries]
    return """/* Generated software-provider instance table. Do not edit. */
#include "socgen_devices.h"
const struct socgen_device socgen_devices[SOCGEN_DEVICE_COUNT] = {{
{}
}};
const uint32_t socgen_device_count = SOCGEN_DEVICE_COUNT;
""".format(stringify(",\n".join(map(stringify, rows))))


def selftests(ir):
    resolution = ir["source_contract"]["project_resolution"]
    entries = devices(ir)
    index_by_name = {entry["name"]: entry["index"] for entry in entries}
    tests = []
    for entry in entries:
        if entry["provider"] == "generic_memory":
            if intersection(entry["flags"], 1) > 0:
                kind = "SOCGEN_TEST_MEMORY_RW"
            else:
                kind = None
        elif entry["provider"] == "uart":
            kind = "SOCGEN_TEST_UART_BASIC"
        elif entry["provider"] == "generic_register":
            kind = "SOCGEN_TEST_REGISTER_RW"
        elif entry["provider"] == "soc_info":
            kind = "SOCGEN_TEST_SOC_INFO"
        else:
            kind = None
        if has_value(kind):
            tests.append(
                [
                    f"{entry['name']}.{stringify(replace_text(kind.lower(), 'socgen_test_', '', 1))}",
                    kind,
                    entry["index"],
                    4294967295,
                ]
            )
    uart = dig(resolution, "system_roles", "console_uart", "primary")
    plic = dig(resolution, "system_roles", "interrupt_controller", "instance")
    clint = dig(resolution, "system_roles", "timer_software_interrupt", "instance")
    tests.append(
        [
            "system.plic_uart_irq",
            "SOCGEN_TEST_PLIC_UART_IRQ",
            index_by_name[plic],
            index_by_name[uart],
        ]
    )
    tests.append(
        [
            "system.clint_software_irq",
            "SOCGEN_TEST_CLINT_SOFTWARE_IRQ",
            index_by_name[clint],
            4294967295,
        ]
    )
    tests.append(
        ["system.clint_timer_irq", "SOCGEN_TEST_CLINT_TIMER_IRQ", index_by_name[clint], 4294967295]
    )
    if dig(resolution, "master_instance", "error_response") == "precise_load_access_fault":
        tests.append(
            ["system.unmapped_fault", "SOCGEN_TEST_UNMAPPED_FAULT", 4294967295, 4294967295]
        )
    return [
        {
            "name": test[0],
            "kind": test[1],
            "device_index": test[2],
            "auxiliary_index": test[3],
            "stage": 1375735808 + index,
        }
        for index, test in enumerate(tests)
    ]


def test_registry_header():
    return """/* Generated software-provider self-test registry. Do not edit. */
#ifndef SOCGEN_TEST_REGISTRY_H
#define SOCGEN_TEST_REGISTRY_H
#include <stdint.h>
#include "socgen_driver.h"
extern const struct socgen_test_case socgen_tests[];
extern const uint32_t socgen_test_count;
#endif
"""


def test_registry_source(ir):
    tests = selftests(ir)

    def build_row_2(test):
        if test["device_index"] == 4294967295:
            device = "UINT32_MAX"
        else:
            device = f"{stringify(test['device_index'])}u"
        if test["auxiliary_index"] == 4294967295:
            auxiliary = "UINT32_MAX"
        else:
            auxiliary = f"{stringify(test['auxiliary_index'])}u"
        return '  { "%s", %s, %s, %s, UINT32_C(0x%08X) }' % (
            test["name"],
            test["kind"],
            device,
            auxiliary,
            test["stage"],
        )

    rows = [build_row_2(test) for test in tests]
    return """/* Generated software-provider self-test registry. Do not edit. */
#include "socgen_test_registry.h"
const struct socgen_test_case socgen_tests[] = {{
{}
}};
const uint32_t socgen_test_count = {}u;
""".format(stringify(",\n".join(map(stringify, rows))), str(len(tests)))


def fixed_address(memory, label):
    address = memory["address"]
    if address["mode"] != "fixed":
        raise Error(f"{label} must have a resolved fixed address")
    return address["value"]


def unmapped_probe_address(regions, address_width):
    candidate = (1 << address_width) - 4096
    while candidate >= 0:
        occupied = any(
            candidate >= region["start"] and candidate < region["end"] for region in regions
        )
        if not has_value(occupied):
            return candidate
        candidate = candidate - 4096
    raise Error("cannot reserve an unmapped software probe address")


def cfg_driver_header(ir):
    name = ir["config"]
    prefix = f"socgen_{name}_ocn_cfg"
    guard = f"SOCGEN_{stringify(name.upper())}_OCN_CFG_H"
    return f'''/* Generated by tools/socgen/socgen.py. Do not edit. */
#ifndef {stringify(guard)}
#define {stringify(guard)}
#include <stdint.h>
#include "{name}.h"

typedef enum {{
  SOCGEN_OCN_CFG_OK = 0,
  SOCGEN_OCN_CFG_BAD_ARGUMENT = -1,
  SOCGEN_OCN_CFG_BAD_ID = -2,
  SOCGEN_OCN_CFG_BAD_VERSION = -3,
  SOCGEN_OCN_CFG_TIMEOUT = -4,
  SOCGEN_OCN_CFG_APPLY_ERROR = -5,
  SOCGEN_OCN_CFG_CANCEL_FAILED = -6
}} socgen_ocn_cfg_result_t;

typedef struct {{
  uintptr_t base;
}} {stringify(prefix)}_t;

uint32_t {stringify(prefix)}_read(const {stringify(prefix)}_t *cfg, uint32_t offset);
void {stringify(prefix)}_write(const {stringify(prefix)}_t *cfg, uint32_t offset, uint32_t value);
socgen_ocn_cfg_result_t {stringify(prefix)}_probe(const {stringify(prefix)}_t *cfg);
socgen_ocn_cfg_result_t {stringify(prefix)}_set_acl_allow(
    const {stringify(prefix)}_t *cfg, uint32_t master, uint32_t word, uint32_t value);
socgen_ocn_cfg_result_t {stringify(prefix)}_set_qos_source(
    const {stringify(prefix)}_t *cfg, uint32_t master, uint32_t value);
socgen_ocn_cfg_result_t {stringify(prefix)}_set_qos_target(
    const {stringify(prefix)}_t *cfg, uint32_t target, uint32_t value);
socgen_ocn_cfg_result_t {stringify(prefix)}_set_qos_aging(
    const {stringify(prefix)}_t *cfg, uint32_t target, uint32_t value);
socgen_ocn_cfg_result_t {stringify(prefix)}_apply(
    const {stringify(prefix)}_t *cfg, uint32_t timeout_cycles);
socgen_ocn_cfg_result_t {stringify(prefix)}_cancel_apply(
    const {stringify(prefix)}_t *cfg, uint32_t timeout_cycles);
void {stringify(prefix)}_resume(const {stringify(prefix)}_t *cfg);
socgen_ocn_cfg_result_t {stringify(prefix)}_snapshot_capture(
    const {stringify(prefix)}_t *cfg, uint16_t *epoch);
void {stringify(prefix)}_snapshot_release(const {stringify(prefix)}_t *cfg);
#endif
'''


def cfg_driver_source(ir):
    name = ir["config"]
    prefix = f"socgen_{name}_ocn_cfg"
    return f'''/* Generated by tools/socgen/socgen.py. Do not edit. */
#include "{name}_ocn_cfg.h"

static uint32_t bit_mask(uint32_t bit) {{ return UINT32_C(1) << bit; }}

uint32_t {stringify(prefix)}_read(const {stringify(prefix)}_t *cfg, uint32_t offset) {{
  return *(volatile const uint32_t *)(cfg->base + (uintptr_t)offset);
}}

void {stringify(prefix)}_write(const {stringify(prefix)}_t *cfg, uint32_t offset, uint32_t value) {{
  *(volatile uint32_t *)(cfg->base + (uintptr_t)offset) = value;
}}

socgen_ocn_cfg_result_t {stringify(prefix)}_probe(const {stringify(prefix)}_t *cfg) {{
  if (cfg == 0 || cfg->base == (uintptr_t)0) return SOCGEN_OCN_CFG_BAD_ARGUMENT;
  if ({stringify(prefix)}_read(cfg, SOCGEN_OCN_CFG_ID_ADDR) != SOCGEN_OCN_CFG_ID_VALUE)
    return SOCGEN_OCN_CFG_BAD_ID;
  if ({stringify(prefix)}_read(cfg, SOCGEN_OCN_CFG_VERSION_ADDR) != SOCGEN_OCN_CFG_VERSION_VALUE)
    return SOCGEN_OCN_CFG_BAD_VERSION;
  return SOCGEN_OCN_CFG_OK;
}}

socgen_ocn_cfg_result_t {stringify(prefix)}_set_acl_allow(
    const {stringify(prefix)}_t *cfg, uint32_t master, uint32_t word, uint32_t value) {{
  if (cfg == 0 || master >= SOCGEN_NUM_MASTERS || word >= SOCGEN_ACL_WORDS)
    return SOCGEN_OCN_CFG_BAD_ARGUMENT;
  {stringify(prefix)}_write(cfg, SOCGEN_OCN_CFG_ACL_ALLOW_BASE +
      (master * SOCGEN_ACL_WORDS + word) * UINT32_C(4), value);
  return SOCGEN_OCN_CFG_OK;
}}

socgen_ocn_cfg_result_t {stringify(prefix)}_set_qos_source(
    const {stringify(prefix)}_t *cfg, uint32_t master, uint32_t value) {{
  if (cfg == 0 || master >= SOCGEN_NUM_MASTERS) return SOCGEN_OCN_CFG_BAD_ARGUMENT;
  {stringify(prefix)}_write(cfg, SOCGEN_OCN_CFG_QOS_SOURCE_BASE + master * UINT32_C(4), value);
  return SOCGEN_OCN_CFG_OK;
}}

socgen_ocn_cfg_result_t {stringify(prefix)}_set_qos_target(
    const {stringify(prefix)}_t *cfg, uint32_t target, uint32_t value) {{
  if (cfg == 0 || target >= SOCGEN_NUM_TARGETS) return SOCGEN_OCN_CFG_BAD_ARGUMENT;
  {stringify(prefix)}_write(cfg, SOCGEN_OCN_CFG_QOS_TARGET_BASE + target * UINT32_C(4), value);
  return SOCGEN_OCN_CFG_OK;
}}

socgen_ocn_cfg_result_t {stringify(prefix)}_set_qos_aging(
    const {stringify(prefix)}_t *cfg, uint32_t target, uint32_t value) {{
  if (cfg == 0 || target >= SOCGEN_NUM_TARGETS) return SOCGEN_OCN_CFG_BAD_ARGUMENT;
  {stringify(prefix)}_write(cfg, SOCGEN_OCN_CFG_QOS_AGING_BASE + target * UINT32_C(4), value);
  return SOCGEN_OCN_CFG_OK;
}}

socgen_ocn_cfg_result_t {stringify(prefix)}_apply(
    const {stringify(prefix)}_t *cfg, uint32_t timeout_cycles) {{
  uint32_t control;
  uint32_t recovery_cycles = timeout_cycles;
  if (cfg == 0 || timeout_cycles == 0) return SOCGEN_OCN_CFG_BAD_ARGUMENT;
  {stringify(prefix)}_write(cfg, SOCGEN_OCN_CFG_CTRL_ADDR,
                  bit_mask(SOCGEN_OCN_CTRL_FABRIC_ENABLE_BIT) |
                  bit_mask(SOCGEN_OCN_CTRL_QUIESCE_BIT) |
                  bit_mask(SOCGEN_OCN_CTRL_CLEAR_APPLY_STATUS_BIT));
  control = bit_mask(SOCGEN_OCN_CTRL_FABRIC_ENABLE_BIT) |
            bit_mask(SOCGEN_OCN_CTRL_QUIESCE_BIT) |
            bit_mask(SOCGEN_OCN_CTRL_APPLY_BIT);
  {stringify(prefix)}_write(cfg, SOCGEN_OCN_CFG_CTRL_ADDR, control);
  while (timeout_cycles-- != 0) {{
    uint32_t status = {stringify(prefix)}_read(cfg, SOCGEN_OCN_CFG_STATUS_ADDR);
    if ((status & bit_mask(SOCGEN_OCN_STATUS_APPLY_ERROR_BIT)) != 0)
      return SOCGEN_OCN_CFG_APPLY_ERROR;
    if ((status & bit_mask(SOCGEN_OCN_STATUS_APPLY_BIT)) == 0 &&
        (status & bit_mask(SOCGEN_OCN_STATUS_IDLE_BIT)) != 0) {{
      {stringify(prefix)}_resume(cfg);
      return SOCGEN_OCN_CFG_OK;
    }}
  }}
  if ({stringify(prefix)}_cancel_apply(cfg, recovery_cycles) != SOCGEN_OCN_CFG_OK)
    return SOCGEN_OCN_CFG_CANCEL_FAILED;
  return SOCGEN_OCN_CFG_TIMEOUT;
}}

socgen_ocn_cfg_result_t {stringify(prefix)}_cancel_apply(
    const {stringify(prefix)}_t *cfg, uint32_t timeout_cycles) {{
  uint32_t control;
  if (cfg == 0 || timeout_cycles == 0) return SOCGEN_OCN_CFG_BAD_ARGUMENT;
  control = bit_mask(SOCGEN_OCN_CTRL_FABRIC_ENABLE_BIT) |
            bit_mask(SOCGEN_OCN_CTRL_QUIESCE_BIT) |
            bit_mask(SOCGEN_OCN_CTRL_CANCEL_APPLY_BIT);
  {stringify(prefix)}_write(cfg, SOCGEN_OCN_CFG_CTRL_ADDR, control);
  while (timeout_cycles-- != 0) {{
    uint32_t status = {stringify(prefix)}_read(cfg, SOCGEN_OCN_CFG_STATUS_ADDR);
    if ((status & bit_mask(SOCGEN_OCN_STATUS_APPLY_BIT)) == 0 &&
        (status & bit_mask(SOCGEN_OCN_STATUS_APPLY_CANCELLED_BIT)) != 0)
      return SOCGEN_OCN_CFG_OK;
  }}
  return SOCGEN_OCN_CFG_CANCEL_FAILED;
}}

void {stringify(prefix)}_resume(const {stringify(prefix)}_t *cfg) {{
  if (cfg != 0)
    {stringify(prefix)}_write(cfg, SOCGEN_OCN_CFG_CTRL_ADDR,
                    bit_mask(SOCGEN_OCN_CTRL_FABRIC_ENABLE_BIT));
}}

socgen_ocn_cfg_result_t {stringify(prefix)}_snapshot_capture(
    const {stringify(prefix)}_t *cfg, uint16_t *epoch) {{
  uint32_t status;
  if (cfg == 0 || epoch == 0) return SOCGEN_OCN_CFG_BAD_ARGUMENT;
  {stringify(prefix)}_write(cfg, SOCGEN_OCN_CFG_SNAPSHOT_CTRL_ADDR,
                  bit_mask(SOCGEN_OCN_SNAPSHOT_CAPTURE_BIT));
  status = {stringify(prefix)}_read(cfg, SOCGEN_OCN_CFG_SNAPSHOT_STATUS_ADDR);
  if ((status & bit_mask(SOCGEN_OCN_SNAPSHOT_VALID_BIT)) == 0)
    return SOCGEN_OCN_CFG_TIMEOUT;
  *epoch = (uint16_t)(status >> SOCGEN_OCN_SNAPSHOT_EPOCH_LSB);
  return SOCGEN_OCN_CFG_OK;
}}

void {stringify(prefix)}_snapshot_release(const {stringify(prefix)}_t *cfg) {{
  if (cfg != 0)
    {stringify(prefix)}_write(cfg, SOCGEN_OCN_CFG_SNAPSHOT_CTRL_ADDR,
                    bit_mask(SOCGEN_OCN_SNAPSHOT_RELEASE_BIT));
}}
'''


def abi_macros(abi):
    lines = []
    lines.append("#define SOCGEN_OCN_CFG_ABI_SCHEMA %du" % (abi["schema"],))
    lines.append("#define SOCGEN_OCN_CFG_ADDR_WIDTH %du" % (abi["address_width"],))
    lines.append("#define SOCGEN_OCN_CFG_DATA_WIDTH %du" % (abi["data_width"],))
    lines.append("#define SOCGEN_OCN_CFG_ID_VALUE 0x%08Xu" % (abi["id_value"],))
    lines.append("#define SOCGEN_OCN_CFG_VERSION_VALUE 0x%08Xu" % (abi["version_value"],))
    for name, value in items(abi["registers"]):
        lines.append("#define SOCGEN_%s 0x%03Xu" % (name, value))
    for name, value in items(abi["fields"]):
        lines.append("#define SOCGEN_%s %du" % (name, value))
    return lines


def macro_name(value):
    return replace_text(stringify(value).upper(), re.compile("[^A-Z0-9_]"), "_")


def dts_name(value):
    return replace_text(stringify(value).lower(), re.compile("[^a-z0-9,._+\\-]"), "-")


def integer(value, label):
    try:
        if type(value) is int:
            return value
        return parse_int(stringify(value), 0)
    except (ValueError, TypeError):
        raise Error(f"{label} must be an integer")
