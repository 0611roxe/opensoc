"""Emit headers, linker inputs, firmware sources and build instructions from resolved IR."""

import re

import socgen.lib.catalog.software_provider_registry as software_provider_registry
import socgen.lib.contracts.simulation_contract as simulation_contract
from socgen.lib.emitters import configuration_driver, software_devices
from socgen.lib.emitters.software_devices import macro_name
from socgen.lib.support import (
    dig,
    group_by,
    inspect_value,
    parse_int,
    unique,
    yaml_text,
)


class Error(Exception):
    pass


WORKLOAD_IDS = {"custom": 0, "register_only": 1}


def emit(resolved_ir: dict) -> dict[str, str]:
    try:
        ir = resolved_ir
        name = ir["config"]
        irq = irq_header(ir)
        linker = linker_script(ir)
        outputs = {
            f"{name}.h": main_header(ir),
            f"{name}_irq.h": irq,
            f"{name}_memory.ldh": linker_fragment(ir),
            f"{name}_linker.ld": linker,
            f"{name}.dtsi": device_tree(ir),
        }
        if ir["configuration_abi"]:
            outputs[f"{name}_ocn_cfg.h"] = configuration_driver.header(ir)
            outputs[f"{name}_ocn_cfg.c"] = configuration_driver.source(ir)
        resolution = dig(ir, "source_contract", "project_resolution") or {}
        if resolution.get("project_schema") == 2:
            bindings = software_provider_registry.resolve(resolution["instances"])
            devices = software_devices.devices(
                bindings, resolution["system_roles"]["console_uart"]["primary"]
            )
            tests = software_devices.selftests(devices, resolution)
            outputs.update(
                {
                    "socgen_platform.h": platform_header(ir),
                    "socgen_info.h": info_header(ir),
                    "socgen_irqs.h": irq,
                    "socgen_linker.ld": linker,
                    "socgen_devices.h": software_devices.devices_header(devices),
                    "socgen_devices.c": software_devices.devices_source(devices),
                    "socgen_test_registry.h": software_devices.registry_header(),
                    "socgen_test_registry.c": software_devices.registry_source(tests),
                    "build_contract.yaml": yaml_text(build_contract(ir, bindings)).removeprefix(
                        "---\n"
                    ),
                    "simulation_contract.yaml": yaml_text(
                        simulation_contract.build(ir)
                    ).removeprefix("---\n"),
                }
            )
        return outputs
    except KeyError as error:
        raise Error(f"resolved IR missing {error.args[0]}") from error
    except simulation_contract.Error as error:
        raise Error(f"simulation contract failed: {error}") from error


def info_header(ir: dict) -> str:
    identity = dig(ir, "source_contract", "project_resolution", "system_identity")
    if not isinstance(identity, dict):
        raise Error("resolved IR has no system identity contract")
    return f'''/* Generated read-only SoC identity contract. Do not edit. */
#ifndef SOCGEN_INFO_H
#define SOCGEN_INFO_H
#include <stdint.h>
#define SOCGEN_EXPECTED_CHIP_ID UINT32_C(0x{identity["chip_id"]:08X})
#define SOCGEN_EXPECTED_SOC_VERSION UINT32_C(0x{identity["soc_version"]:08X})
#define SOCGEN_EXPECTED_CONFIG_HASH_LO UINT32_C(0x{identity["config_hash_lo"]:08X})
#define SOCGEN_EXPECTED_CONFIG_HASH_HI UINT32_C(0x{identity["config_hash_hi"]:08X})
#define SOCGEN_EXPECTED_BOOT_ADDR_LO UINT32_C(0x{identity["boot_addr_lo"]:08X})
#define SOCGEN_EXPECTED_BOOT_ADDR_HI UINT32_C(0x{identity["boot_addr_hi"]:08X})
#define SOCGEN_CONFIG_SHA256 "{identity["config_sha256"]}"
#endif
'''


def device_tree(ir: dict) -> str:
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
    for region in sorted(ir["regions"], key=lambda region: region["index"]):
        name = dts_name(region["name"])
        start_address = region["start"]
        size = region["end"] - start_address
        lines.append("")
        lines.append("    %s@%x {" % (name, start_address))
        lines.append('      compatible = "opensoc,generated-region";')
        lines.append("      reg = <0x%08x 0x%08x>;" % (start_address, size))
        lines.append("      socgen,region-index = <%d>;" % (region["index"],))
        lines.append("      socgen,target-index = <%d>;" % (region["target_index"],))
        kind = region.get("attributes", {}).get("kind", "mmio")
        lines.append(f'      socgen,kind = "{kind}";')
        alias_of = region.get("attributes", {}).get("alias_of")
        if alias_of is not None:
            lines.append(f'      socgen,alias-of = "{alias_of}";')
        sources = [interrupt["source"] for interrupt in irq_by_owner.get(region["name"], [])]
        if sources:
            lines.append(f"      socgen,irq-sources = <{' '.join(map(str, sources))}>;")
        lines.append('      status = "okay";')
        lines.append("    };")
    lines.append("  };")
    lines.append("};")
    return "\n".join(lines) + "\n"


def main_header(ir: dict) -> str:
    name = ir["config"]
    fabric = ir["fabric"]
    lines = []
    lines.append("/* Generated by tools/socgen/socgen.py. Do not edit. */")
    lines.append(f"#ifndef SOCGEN_{name.upper()}_H")
    lines.append(f"#define SOCGEN_{name.upper()}_H")
    lines.append(f"#define SOCGEN_SCHEMA {ir['config_schema']}u")
    lines.append(f"#define SOCGEN_NUM_MASTERS {len(ir['masters'])}u")
    lines.append(f"#define SOCGEN_NUM_TARGETS {len(ir['targets'])}u")
    lines.append(f"#define SOCGEN_NUM_REGIONS {len(ir['regions'])}u")
    lines.append("#define SOCGEN_ACL_WORDS ((SOCGEN_NUM_REGIONS + 31u) / 32u)")
    lines.append(f"#define SOCGEN_FABRIC_DATA_WIDTH {fabric['data_width']}u")
    lines.append(f"#define SOCGEN_LOCAL_ID_WIDTH {fabric['local_id_width']}u")
    lines.append(f"#define SOCGEN_TARGET_ID_WIDTH {fabric['target_id_width']}u")
    for master in ir["masters"]:
        lines.append(
            "#define SOCGEN_MASTER_%s_INDEX %du" % (macro_name(master["name"]), master["index"])
        )
    for target in ir["targets"]:
        lines.append(
            "#define SOCGEN_TARGET_%s_INDEX %du" % (macro_name(target["name"]), target["index"])
        )
    management = ir["features"].get("runtime_config", {"enabled": False})
    if management.get("enabled", False):
        lines.append("#define SOCGEN_OCN_CFG_BASE 0x%08Xu" % (management["base_address"],))
        lines.append(
            "#define SOCGEN_OCN_CFG_BOOT_REGION_MASK 0x%08Xu"
            % (management.get("boot_region_mask", 0),)
        )
        lines.append(
            "#define SOCGEN_OCN_CFG_RESET_FABRIC_ENABLE %du"
            % (1 if management.get("reset_fabric_enable", False) else 0,)
        )
    if ir["configuration_abi"]:
        lines.extend(configuration_driver.abi_macros(ir["configuration_abi"]))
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
    return "\n".join(lines) + "\n"


def memory_by_role(memories: dict, role: str) -> tuple[str, dict]:
    for name, memory in sorted(memories.items()):
        if memory["role"] == role:
            return name, memory
    raise Error(f"project has no {role} memory")


def platform_header(ir: dict) -> str:
    resolution = ir["source_contract"]["project_resolution"]
    roles = resolution["system_roles"]
    instances = {instance["name"]: instance for instance in resolution["instances"]}
    regions = {region["name"]: region for region in ir["regions"]}
    first_irq = {}
    for interrupt in ir["interrupts"]:
        first_irq.setdefault(interrupt.get("owner"), interrupt["source"])
    boot_name, boot = memory_by_role(resolution["memories"], "boot")
    data_name, data = memory_by_role(resolution["memories"], "data")
    uart_name = roles["console_uart"]["primary"]
    uart = instances[uart_name]
    plic = instances[roles["interrupt_controller"]["instance"]]
    clint = instances[roles["timer_software_interrupt"]["instance"]]
    if uart_name not in first_irq:
        raise Error(f"primary console {uart_name} has no IRQ")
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
    data_base = (
        regions[data_name]["start"]
        if data_name in regions
        else fixed_address(data, f"data memory {data_name}")
    )
    boot_base = fixed_address(boot, f"boot memory {boot_name}")
    unmapped = unmapped_probe_address(ir["regions"], ir["fabric"]["address_width"])
    instance_macros = []
    for name in sorted(instances):
        region = regions.get(name)
        if region is None:
            continue
        macro = macro_name(name)
        instance_macros.extend(
            [
                f"#define SOCGEN_{macro}_BASE UINT32_C(0x{region['start']:08X})",
                f"#define SOCGEN_{macro}_SIZE UINT32_C(0x{region['end'] - region['start']:08X})",
            ]
        )
        if name in first_irq:
            instance_macros.append(f"#define SOCGEN_{macro}_IRQ {first_irq[name]}u")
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
        "#define SOCGEN_CONSOLE_UART_IRQ %du" % (first_irq[uart_name],),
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
        "#define SOCGEN_PRECISE_LOAD_ACCESS_FAULT %du" % (1 if precise_load_fault else 0,),
        "#define SOCGEN_RECOVERABLE_BUS_ERROR %du"
        % (1 if error_response == "recoverable_bus_error" else 0,),
        "#define SOCGEN_FAIL_CLOSED_BUS_ERROR %du" % (1 if error_response == "fail_closed" else 0,),
        "#define SOCGEN_UNMAPPED_PROBE_ADDRESS UINT32_C(0x%08X)" % (unmapped,),
        *instance_macros,
        "#endif",
    ]
    return "\n".join(lines) + "\n"


def irq_header(ir: dict) -> str:
    name = ir["config"]
    interrupts = ir["interrupts"]
    lines = []
    lines.append("/* Generated by tools/socgen/socgen.py. Do not edit. */")
    lines.append(f"#ifndef SOCGEN_{name.upper()}_IRQ_H")
    lines.append(f"#define SOCGEN_{name.upper()}_IRQ_H")
    lines.append("typedef enum {")
    if not interrupts:
        lines.append(f"  SOCGEN_{name.upper()}_IRQ_NONE = 0u")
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
    return "\n".join(lines) + "\n"


def linker_fragment(ir: dict) -> str:
    (image_base, region) = image_region(ir)
    lines = []
    lines.append("/* Generated by tools/socgen/socgen.py. Do not edit. */")
    lines.append("MEMORY")
    lines.append("{")
    window_size = region["end"] - region["start"]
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
    return "\n".join(lines) + "\n"


def linker_script(ir: dict) -> str:
    (image_base, region) = image_region(ir)
    window_size = region["end"] - region["start"]
    implemented_size = region.get("implementation", {}).get("implemented_size", window_size)
    return f"""/* Generated by tools/socgen/socgen.py. Do not edit. */
OUTPUT_ARCH(riscv)
ENTRY(_start)

MEMORY
{{
  SOCGEN_IMAGE (rwx) : ORIGIN = 0x{region["start"]:08X}, LENGTH = 0x{implemented_size:08X}
}}

PROVIDE(__socgen_image_base = 0x{image_base:08X});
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


def image_region(ir: dict) -> tuple[int, dict]:
    image_base = integer(ir["software"]["image_base"], "software.image_base")
    region = next(
        (
            entry
            for entry in ir["regions"]
            if image_base >= entry["start"] and image_base < entry["end"]
        ),
        None,
    )
    if region is None:
        raise Error("software.image_base 0x%08x is outside all regions" % (image_base,))
    return image_base, region


def build_contract(ir: dict, bindings: list[dict]) -> dict:
    resolution = ir["source_contract"]["project_resolution"]
    software = resolution["software_contract"]
    memories = resolution["memories"]
    boot_name, boot = memory_by_role(memories, "boot")
    boot_base = fixed_address(boot, f"boot memory {boot_name}")
    profile = software.get("profile", "custom")
    sources = software["sources"]
    generated_sources = []
    generated_headers = software.get("generated_headers", [])
    include_dirs = software.get("include_dirs", [])
    headers = software.get("headers", [])
    if profile == "baremetal_selftest":
        provider_sources = sorted(
            {source for instance in bindings for source in instance["software"]["sources"]}
        )
        provider_headers = sorted(
            {header for instance in bindings for header in instance["software"]["headers"]}
        )
        sources = unique([*software_provider_registry.SELFTEST_SUPPORT_SOURCES, *provider_sources])
        generated_sources = ["socgen_devices.c", "socgen_test_registry.c"]
        generated_headers = unique(
            generated_headers + ["socgen_devices.h", "socgen_info.h", "socgen_test_registry.h"]
        )
        include_dirs = unique(include_dirs + ["software/socgen/include"])
        headers = sorted(unique(headers + provider_headers))
    compiled = {software["startup"], *sources}
    headers = [path for path in headers if path not in compiled]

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


def fixed_address(memory: dict, label: str) -> int:
    address = memory["address"]
    if address["mode"] != "fixed":
        raise Error(f"{label} must have a resolved fixed address")
    return address["value"]


def unmapped_probe_address(regions: list[dict], address_width: int) -> int:
    candidate = (1 << address_width) - 4096
    while candidate >= 0:
        occupied = any(
            candidate >= region["start"] and candidate < region["end"] for region in regions
        )
        if not occupied:
            return candidate
        candidate = candidate - 4096
    raise Error("cannot reserve an unmapped software probe address")


def dts_name(value: str) -> str:
    return re.sub("[^a-z0-9,._+-]", "-", value.lower())


def integer(value: int | str, label: str) -> int:
    try:
        return parse_int(value, 0)
    except (ValueError, TypeError) as error:
        raise Error(f"{label} must be an integer") from error
