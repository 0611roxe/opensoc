# frozen_string_literal: true

# Emits the software-visible address, interrupt and linker contract using only
# a saved Resolved IR document.
require 'yaml'
require_relative '../contracts/simulation_contract'
require_relative '../catalog/software_provider_registry'

module SocgenSoftwareEmitter
  class Error < StandardError; end

  WORKLOAD_IDS = {
    'custom' => 0, 'register_only' => 1
  }.freeze

  module_function

  def emit(resolved_ir)
    name = resolved_ir.fetch('config')
    outputs = {
      "#{name}.h" => main_header(resolved_ir),
      "#{name}_irq.h" => irq_header(resolved_ir),
      "#{name}_memory.ldh" => linker_fragment(resolved_ir),
      "#{name}_linker.ld" => linker_script(resolved_ir),
      "#{name}.dtsi" => device_tree(resolved_ir)
    }
    unless resolved_ir.fetch('configuration_abi').empty?
      outputs["#{name}_ocn_cfg.h"] = cfg_driver_header(resolved_ir)
      outputs["#{name}_ocn_cfg.c"] = cfg_driver_source(resolved_ir)
    end
    if resolved_ir.dig('source_contract', 'project_resolution', 'project_schema') == 2
      outputs.merge!(
        'socgen_platform.h' => platform_header(resolved_ir),
        'socgen_info.h' => info_header(resolved_ir),
        'socgen_irqs.h' => irq_header(resolved_ir),
        'socgen_linker.ld' => linker_script(resolved_ir),
        'socgen_devices.h' => devices_header(resolved_ir),
        'socgen_devices.c' => devices_source(resolved_ir),
        'socgen_test_registry.h' => test_registry_header,
        'socgen_test_registry.c' => test_registry_source(resolved_ir),
        'build_contract.yaml' => YAML.dump(build_contract(resolved_ir)).sub(/\A---\s*\n/, ''),
        'simulation_contract.yaml' => YAML.dump(
          SocgenSimulationContract.build(resolved_ir)
        ).sub(/\A---\s*\n/, '')
      )
    end
    outputs
  rescue KeyError => error
    raise Error, "resolved IR missing #{error.key}"
  rescue SocgenSimulationContract::Error => error
    raise Error, "simulation contract failed: #{error.message}"
  end

  def info_header(ir)
    identity = ir.dig('source_contract', 'project_resolution', 'system_identity')
    raise Error, 'resolved IR has no system identity contract' unless identity.is_a?(Hash)
    <<~HEADER
      /* Generated read-only SoC identity contract. Do not edit. */
      #ifndef SOCGEN_INFO_H
      #define SOCGEN_INFO_H
      #include <stdint.h>
      #define SOCGEN_EXPECTED_CHIP_ID UINT32_C(0x#{format('%08X', identity.fetch('chip_id'))})
      #define SOCGEN_EXPECTED_SOC_VERSION UINT32_C(0x#{format('%08X', identity.fetch('soc_version'))})
      #define SOCGEN_EXPECTED_CONFIG_HASH_LO UINT32_C(0x#{format('%08X', identity.fetch('config_hash_lo'))})
      #define SOCGEN_EXPECTED_CONFIG_HASH_HI UINT32_C(0x#{format('%08X', identity.fetch('config_hash_hi'))})
      #define SOCGEN_EXPECTED_BOOT_ADDR_LO UINT32_C(0x#{format('%08X', identity.fetch('boot_addr_lo'))})
      #define SOCGEN_EXPECTED_BOOT_ADDR_HI UINT32_C(0x#{format('%08X', identity.fetch('boot_addr_hi'))})
      #define SOCGEN_CONFIG_SHA256 "#{identity.fetch('config_sha256')}"
      #endif
    HEADER
  end

  # This is a topology/address contract, not a vendor-IP binding. Catalog
  # software providers may replace the generic compatible string when a real
  # peripheral driver is selected.
  def device_tree(ir)
    irq_by_owner = ir.fetch('interrupts').group_by { |interrupt| interrupt.fetch('owner', '') }
    lines = []
    lines << '/dts-v1/;'
    lines << ''
    lines << '/ {'
    lines << '  #address-cells = <1>;'
    lines << '  #size-cells = <1>;'
    lines << ''
    lines << '  socgen_bus: socgen-bus {'
    lines << '    compatible = "simple-bus";'
    lines << '    #address-cells = <1>;'
    lines << '    #size-cells = <1>;'
    lines << '    ranges;'
    ir.fetch('regions').sort_by { |region| region.fetch('index') }.each do |region|
      name = dts_name(region.fetch('name'))
      start_address = region.fetch('start')
      size = region.fetch('end') - start_address
      lines << ''
      lines << format('    %s@%x {', name, start_address)
      lines << '      compatible = "opensoc,generated-region";'
      lines << format('      reg = <0x%08x 0x%08x>;', start_address, size)
      lines << format('      socgen,region-index = <%d>;', region.fetch('index'))
      lines << format('      socgen,target-index = <%d>;', region.fetch('target_index'))
      kind = region.fetch('attributes', {}).fetch('kind', 'mmio')
      lines << "      socgen,kind = \"#{kind}\";"
      alias_of = region.fetch('attributes', {})['alias_of']
      lines << "      socgen,alias-of = \"#{alias_of}\";" if alias_of
      sources = irq_by_owner.fetch(region.fetch('name'), []).map { |interrupt| interrupt.fetch('source') }
      lines << "      socgen,irq-sources = <#{sources.join(' ')}>;" unless sources.empty?
      lines << '      status = "okay";'
      lines << '    };'
    end
    lines << '  };'
    lines << '};'
    lines.join("\n") + "\n"
  end

  def main_header(ir)
    name = ir.fetch('config')
    fabric = ir.fetch('fabric')
    lines = []
    lines << '/* Generated by tools/socgen/socgen.rb. Do not edit. */'
    lines << "#ifndef SOCGEN_#{name.upcase}_H"
    lines << "#define SOCGEN_#{name.upcase}_H"
    lines << "#define SOCGEN_SCHEMA #{ir.fetch('config_schema')}u"
    lines << "#define SOCGEN_NUM_MASTERS #{ir.fetch('masters').length}u"
    lines << "#define SOCGEN_NUM_TARGETS #{ir.fetch('targets').length}u"
    lines << "#define SOCGEN_NUM_REGIONS #{ir.fetch('regions').length}u"
    lines << "#define SOCGEN_ACL_WORDS ((SOCGEN_NUM_REGIONS + 31u) / 32u)"
    lines << "#define SOCGEN_FABRIC_DATA_WIDTH #{fabric.fetch('data_width')}u"
    lines << "#define SOCGEN_LOCAL_ID_WIDTH #{fabric.fetch('local_id_width')}u"
    lines << "#define SOCGEN_TARGET_ID_WIDTH #{fabric.fetch('target_id_width')}u"
    ir.fetch('masters').each do |master|
      lines << format('#define SOCGEN_MASTER_%s_INDEX %du', macro_name(master.fetch('name')),
                      master.fetch('index'))
    end
    ir.fetch('targets').each do |target|
      lines << format('#define SOCGEN_TARGET_%s_INDEX %du', macro_name(target.fetch('name')),
                      target.fetch('index'))
    end
    management = ir.fetch('features').fetch('runtime_config', { 'enabled' => false })
    if management.fetch('enabled', false)
      lines << format('#define SOCGEN_OCN_CFG_BASE 0x%08Xu', management.fetch('base_address'))
      lines << format('#define SOCGEN_OCN_CFG_BOOT_REGION_MASK 0x%08Xu',
                      management.fetch('boot_region_mask', 0))
      lines << format('#define SOCGEN_OCN_CFG_RESET_FABRIC_ENABLE %du',
                      management.fetch('reset_fabric_enable', false) ? 1 : 0)
    end
    lines.concat(abi_macros(ir.fetch('configuration_abi'))) unless ir.fetch('configuration_abi').empty?
    ir.fetch('regions').each do |region|
      macro = macro_name(region.fetch('name'))
      lines << format('#define SOCGEN_REGION_%s_START 0x%08Xu', macro, region.fetch('start'))
      lines << format('#define SOCGEN_REGION_%s_END 0x%08Xu', macro, region.fetch('end'))
      lines << format('#define SOCGEN_REGION_%s_INDEX %du', macro, region.fetch('index'))
    end
    ir.fetch('interrupts').each do |interrupt|
      lines << format('#define SOCGEN_IRQ_%s %du', macro_name(interrupt.fetch('name')), interrupt.fetch('source'))
    end
    lines << '#endif'
    lines.join("\n") + "\n"
  end

  def platform_header(ir)
    resolution = ir.dig('source_contract', 'project_resolution') || {}
    roles = resolution.fetch('system_roles')
    instances = resolution.fetch('instances').to_h { |instance| [instance.fetch('name'), instance] }
    memories = resolution.fetch('memories')
    boot_name, boot = memories.find { |_name, memory| memory.fetch('role') == 'boot' }
    data_name, data = memories.select { |_name, memory| memory.fetch('role') == 'data' }.sort_by(&:first).fetch(0)
    uart_name = roles.dig('console_uart', 'primary')
    plic_name = roles.dig('interrupt_controller', 'instance')
    clint_name = roles.dig('timer_software_interrupt', 'instance')
    uart = instances.fetch(uart_name)
    plic = instances.fetch(plic_name)
    clint = instances.fetch(clint_name)
    irq = ir.fetch('interrupts').find { |interrupt| interrupt.fetch('owner', '') == uart_name }
    mailbox = resolution.fetch('software_contract').fetch('pass_mailbox')
    workload = resolution.fetch('software_contract').fetch('workload', 'custom')
    stress_iterations = resolution.fetch('software_contract').fetch('stress_iterations', 0)
    stress_seed = resolution.fetch('software_contract').fetch('stress_seed', 1)
    error_response = resolution.dig('master_instance', 'error_response')
    error_modes = %w[precise_load_access_fault recoverable_bus_error fail_closed]
    raise Error, "unsupported Core error response capability #{error_response.inspect}" unless
      error_modes.include?(error_response)
    precise_load_fault = error_response == 'precise_load_access_fault'
    data_region = ir.fetch('regions').find { |region| region.fetch('name') == data_name }
    data_base = data_region ? data_region.fetch('start') : fixed_address(data, "data memory #{data_name}")
    boot_base = fixed_address(boot, "boot memory #{boot_name}")
    unmapped = unmapped_probe_address(ir.fetch('regions'), ir.dig('fabric', 'address_width'))
    instance_macros = instances.values.sort_by { |instance| instance.fetch('name') }.flat_map do |instance|
      macro = macro_name(instance.fetch('name'))
      region = ir.fetch('regions').find { |entry| entry.fetch('name') == instance.fetch('name') }
      next [] unless region

      interrupt = ir.fetch('interrupts').find do |entry|
        entry.fetch('owner', '') == instance.fetch('name')
      end
      values = [
        format('#define SOCGEN_%s_BASE UINT32_C(0x%08X)', macro, region.fetch('start')),
        format('#define SOCGEN_%s_SIZE UINT32_C(0x%08X)', macro, region.fetch('end') - region.fetch('start'))
      ]
      values << format('#define SOCGEN_%s_IRQ %du', macro, interrupt.fetch('source')) if interrupt
      values
    end
    lines = [
      '/* Generated project software ABI. Do not edit. */',
      '#ifndef SOCGEN_PLATFORM_H', '#define SOCGEN_PLATFORM_H', '#include <stdint.h>',
      format('#define SOCGEN_BOOT_MEMORY_BASE UINT32_C(0x%08X)', boot_base),
      format('#define SOCGEN_BOOT_MEMORY_SIZE UINT32_C(0x%08X)', boot.fetch('size')),
      format('#define SOCGEN_DATA_MEMORY_BASE UINT32_C(0x%08X)', data_base),
      format('#define SOCGEN_DATA_MEMORY_SIZE UINT32_C(0x%08X)', data.fetch('size')),
      format('#define SOCGEN_CONSOLE_UART_BASE UINT32_C(0x%08X)', uart.fetch('base')),
      format('#define SOCGEN_CONSOLE_UART_IRQ %du', irq.fetch('source')),
      format('#define SOCGEN_PLIC_BASE UINT32_C(0x%08X)', plic.fetch('base')),
      format('#define SOCGEN_PLIC_SOURCE_COUNT %du', plic.dig('parameters', 'source_count')),
      format('#define SOCGEN_PLIC_TARGET_COUNT %du', plic.dig('parameters', 'target_count')),
      '#define SOCGEN_PLIC_MACHINE_CONTEXT 0u',
      format('#define SOCGEN_CLINT_BASE UINT32_C(0x%08X)', clint.fetch('base')),
      format('#define SOCGEN_CLINT_HART_COUNT %du', clint.dig('parameters', 'hart_count')),
      format('#define SOCGEN_PASS_MAILBOX_ADDRESS UINT32_C(0x%08X)', data_base + mailbox.fetch('offset')),
      format('#define SOCGEN_PASS_MAILBOX_VALUE UINT32_C(0x%08X)', mailbox.fetch('value')),
      format('#define SOCGEN_FAIL_MAILBOX_VALUE UINT32_C(0x%08X)', mailbox.fetch('fail_value')),
      '#define SOCGEN_WORKLOAD_CUSTOM 0u',
      '#define SOCGEN_WORKLOAD_REGISTER_ONLY 1u',
      format('#define SOCGEN_WORKLOAD_ID %du', WORKLOAD_IDS.fetch(workload)),
      format('#define SOCGEN_STRESS_ITERATIONS %du', stress_iterations),
      format('#define SOCGEN_STRESS_SEED UINT32_C(0x%08X)', stress_seed),
      format('#define SOCGEN_PRECISE_LOAD_ACCESS_FAULT %du', precise_load_fault ? 1 : 0),
      format('#define SOCGEN_RECOVERABLE_BUS_ERROR %du', error_response == 'recoverable_bus_error' ? 1 : 0),
      format('#define SOCGEN_FAIL_CLOSED_BUS_ERROR %du', error_response == 'fail_closed' ? 1 : 0),
      format('#define SOCGEN_UNMAPPED_PROBE_ADDRESS UINT32_C(0x%08X)', unmapped),
      *instance_macros,
      '#endif'
    ]
    lines.join("\n") + "\n"
  end

  def irq_header(ir)
    name = ir.fetch('config')
    interrupts = ir.fetch('interrupts')
    lines = []
    lines << '/* Generated by tools/socgen/socgen.rb. Do not edit. */'
    lines << "#ifndef SOCGEN_#{name.upcase}_IRQ_H"
    lines << "#define SOCGEN_#{name.upcase}_IRQ_H"
    lines << 'typedef enum {'
    if interrupts.empty?
      lines << "  SOCGEN_#{name.upcase}_IRQ_NONE = 0u"
    else
      interrupts.each_with_index do |interrupt, index|
        suffix = index == interrupts.length - 1 ? '' : ','
        lines << format('  SOCGEN_%s_IRQ_%s = %du%s', name.upcase,
                        macro_name(interrupt.fetch('name')), interrupt.fetch('source'), suffix)
      end
    end
    lines << "} socgen_#{name}_irq_t;"
    lines << '#endif'
    lines.join("\n") + "\n"
  end

  def linker_fragment(ir)
    image_base, region = image_region(ir)

    lines = []
    lines << '/* Generated by tools/socgen/socgen.rb. Do not edit. */'
    lines << 'MEMORY'
    lines << '{'
    window_size = region.fetch('end') - region.fetch('start')
    implemented_size = region.fetch('implementation', {}).fetch('implemented_size', window_size)
    lines << format('  SOCGEN_IMAGE (rwx) : ORIGIN = 0x%08X, LENGTH = 0x%08X',
                    region.fetch('start'), implemented_size)
    lines << '}'
    lines << format('PROVIDE(__socgen_image_base = 0x%08X);', image_base)
    ir.fetch('regions').each do |entry|
      symbol = macro_name(entry.fetch('name'))
      lines << format('PROVIDE(SOCGEN_REGION_%s_START = 0x%08X);', symbol, entry.fetch('start'))
      lines << format('PROVIDE(SOCGEN_REGION_%s_END = 0x%08X);', symbol, entry.fetch('end'))
    end
    lines.join("\n") + "\n"
  end

  def linker_script(ir)
    image_base, region = image_region(ir)
    window_size = region.fetch('end') - region.fetch('start')
    implemented_size = region.fetch('implementation', {}).fetch('implemented_size', window_size)
    <<~LINKER
      /* Generated by tools/socgen/socgen.rb. Do not edit. */
      OUTPUT_ARCH(riscv)
      ENTRY(_start)

      MEMORY
      {
        SOCGEN_IMAGE (rwx) : ORIGIN = 0x#{format('%08X', region.fetch('start'))}, LENGTH = 0x#{format('%08X', implemented_size)}
      }

      PROVIDE(__socgen_image_base = 0x#{format('%08X', image_base)});
      SECTIONS
      {
        . = __socgen_image_base;
        .text : ALIGN(4) { KEEP(*(.text.start)) KEEP(*(.text.trap)) *(.text*) *(.rodata*) } > SOCGEN_IMAGE
        .data : ALIGN(8) { *(.sdata*) *(.data*) } > SOCGEN_IMAGE
        .bss (NOLOAD) : ALIGN(8) {
          PROVIDE(__bss_start = .);
          *(.sbss*) *(.bss*) *(COMMON)
          . = ALIGN(8);
          PROVIDE(__bss_end = .);
        } > SOCGEN_IMAGE
        . = ORIGIN(SOCGEN_IMAGE) + LENGTH(SOCGEN_IMAGE);
        PROVIDE(__stack_top = .);
      }
    LINKER
  end

  def image_region(ir)
    image_base = integer(ir.fetch('software').fetch('image_base'), 'software.image_base')
    region = ir.fetch('regions').find do |entry|
      image_base >= entry.fetch('start') && image_base < entry.fetch('end')
    end
    raise Error, format('software.image_base 0x%08x is outside all regions', image_base) unless region

    [image_base, region]
  end

  def build_contract(ir)
    resolution = ir.fetch('source_contract').fetch('project_resolution')
    software = resolution.fetch('software_contract')
    memories = resolution.fetch('memories')
    boot_name, boot = memories.find { |_name, memory| memory.fetch('role') == 'boot' }
    boot_base = fixed_address(boot, "boot memory #{boot_name}")
    profile = software.fetch('profile', 'custom')
    instances = resolution.fetch('instances')
    bindings = SocgenSoftwareProviderRegistry.resolve(instances)
    provider_sources = bindings.flat_map do |instance|
      instance.fetch('software').fetch('sources')
    end.uniq.sort
    provider_headers = bindings.flat_map do |instance|
      instance.fetch('software').fetch('headers')
    end.uniq.sort
    sources = software.fetch('sources')
    generated_sources = []
    generated_headers = software.fetch('generated_headers', [])
    include_dirs = software.fetch('include_dirs', [])
    headers = software.fetch('headers', [])
    if profile == 'baremetal_selftest'
      sources = [*SocgenSoftwareProviderRegistry::SELFTEST_SUPPORT_SOURCES, *provider_sources].uniq
      generated_sources = %w[socgen_devices.c socgen_test_registry.c]
      generated_headers = (generated_headers + %w[socgen_devices.h socgen_info.h socgen_test_registry.h]).uniq
      include_dirs = (include_dirs + ['software/socgen/include']).uniq
      headers = (headers + provider_headers).uniq.sort
    end
    headers = headers - [software.fetch('startup'), *sources]
    {
      'schema' => 1, 'config' => ir.fetch('config'),
      'project_schema' => resolution.fetch('project_schema'),
      'software_profile' => profile,
      'software_workload' => software.fetch('workload', 'custom'),
      'design_top' => "socgen_#{ir.fetch('config')}_design_top",
      'memory_data_width' => ir.fetch('fabric').fetch('data_width'),
      'xlen' => software.fetch('xlen'), 'march' => software.fetch('march'), 'mabi' => software.fetch('mabi'),
      'startup' => software.fetch('startup'), 'sources' => sources,
      'generated_sources' => generated_sources, 'generated_headers' => generated_headers,
      'headers' => headers, 'include_dirs' => include_dirs,
      'software_providers' => bindings.map do |instance|
        binding = instance.fetch('software')
        {
          'instance' => instance.fetch('name'), 'type' => instance.fetch('type'),
          'provider' => binding.fetch('provider'), 'abi' => binding.fetch('abi'),
          'driver' => binding.fetch('driver'), 'test_adapter' => binding.fetch('test_adapter')
        }
      end,
      'image_base' => software.fetch('image_base'), 'image_limit' => boot_base + boot.fetch('size'),
      'timeout_cycles' => resolution.fetch('simulation_contract').fetch('timeout_cycles'),
      'artifacts' => {
        'platform_header' => 'socgen_platform.h', 'irq_header' => 'socgen_irqs.h',
        'linker' => 'socgen_linker.ld'
      }
    }
  end

  def devices(ir)
    resolution = ir.fetch('source_contract').fetch('project_resolution')
    roles = resolution.fetch('system_roles')
    primary_uart = roles.dig('console_uart', 'primary')
    SocgenSoftwareProviderRegistry.resolve(resolution.fetch('instances')).each_with_index.map do |instance, index|
      binding = instance.fetch('software')
      flags = 0
      flags |= 1 unless binding.fetch('provider') == 'soc_info' ||
                        instance.dig('parameters', 'read_only') == true
      flags |= 2 if instance.fetch('name') == primary_uart
      flags |= 4 if binding.fetch('provider') == 'generic_memory'
      parameters = case binding.fetch('provider')
                   when 'riscv_plic'
                     [instance.dig('parameters', 'source_count'), instance.dig('parameters', 'target_count')]
                   when 'riscv_clint'
                     [instance.dig('parameters', 'hart_count'), 0]
                   else
                     [0, 0]
                   end
      {
        'index' => index, 'name' => instance.fetch('name'), 'type' => instance.fetch('type'),
        'provider' => binding.fetch('provider'), 'provider_id' => binding.fetch('id'),
        'base' => instance.fetch('base'), 'size' => instance.fetch('size'),
        'irq' => instance.fetch('irq_sources', []).fetch(0, 0xffff_ffff),
        'flags' => flags, 'parameter0' => parameters.fetch(0) || 0,
        'parameter1' => parameters.fetch(1) || 0
      }
    end
  end

  def devices_header(ir)
    entries = devices(ir)
    macros = entries.map do |entry|
      "#define SOCGEN_DEVICE_#{macro_name(entry.fetch('name'))}_INDEX #{entry.fetch('index')}u"
    end
    <<~HEADER
      /* Generated software-provider instance table. Do not edit. */
      #ifndef SOCGEN_DEVICES_H
      #define SOCGEN_DEVICES_H
      #include <stdint.h>
      #include "socgen_driver.h"
      #define SOCGEN_DEVICE_COUNT #{entries.length}u
      #{macros.join("\n")}
      extern const struct socgen_device socgen_devices[SOCGEN_DEVICE_COUNT];
      extern const uint32_t socgen_device_count;
      #endif
    HEADER
  end

  def devices_source(ir)
    entries = devices(ir)
    rows = entries.map do |entry|
      irq = entry.fetch('irq') == 0xffff_ffff ? 'UINT32_MAX' : "#{entry.fetch('irq')}u"
      format(
        '  { "%s", %du, (uintptr_t)UINT32_C(0x%08X), UINT32_C(0x%08X), %s, %du, %du, %du }',
        entry.fetch('name'), entry.fetch('provider_id'), entry.fetch('base'), entry.fetch('size'),
        irq,
        entry.fetch('flags'), entry.fetch('parameter0'), entry.fetch('parameter1')
      )
    end
    <<~SOURCE
      /* Generated software-provider instance table. Do not edit. */
      #include "socgen_devices.h"
      const struct socgen_device socgen_devices[SOCGEN_DEVICE_COUNT] = {
      #{rows.join(",\n")}
      };
      const uint32_t socgen_device_count = SOCGEN_DEVICE_COUNT;
    SOURCE
  end

  def selftests(ir)
    resolution = ir.fetch('source_contract').fetch('project_resolution')
    entries = devices(ir)
    index_by_name = entries.to_h { |entry| [entry.fetch('name'), entry.fetch('index')] }
    tests = []
    entries.each do |entry|
      kind = case entry.fetch('provider')
             when 'generic_memory'
               (entry.fetch('flags') & 1).positive? ? 'SOCGEN_TEST_MEMORY_RW' : nil
             when 'uart' then 'SOCGEN_TEST_UART_BASIC'
             when 'generic_register' then 'SOCGEN_TEST_REGISTER_RW'
             when 'soc_info' then 'SOCGEN_TEST_SOC_INFO'
             end
      tests << ["#{entry.fetch('name')}.#{kind.downcase.sub('socgen_test_', '')}", kind,
                entry.fetch('index'), 0xffff_ffff] if kind
    end
    uart = resolution.dig('system_roles', 'console_uart', 'primary')
    plic = resolution.dig('system_roles', 'interrupt_controller', 'instance')
    clint = resolution.dig('system_roles', 'timer_software_interrupt', 'instance')
    tests << ['system.plic_uart_irq', 'SOCGEN_TEST_PLIC_UART_IRQ', index_by_name.fetch(plic), index_by_name.fetch(uart)]
    tests << ['system.clint_software_irq', 'SOCGEN_TEST_CLINT_SOFTWARE_IRQ', index_by_name.fetch(clint), 0xffff_ffff]
    tests << ['system.clint_timer_irq', 'SOCGEN_TEST_CLINT_TIMER_IRQ', index_by_name.fetch(clint), 0xffff_ffff]
    if resolution.dig('master_instance', 'error_response') == 'precise_load_access_fault'
      tests << ['system.unmapped_fault', 'SOCGEN_TEST_UNMAPPED_FAULT', 0xffff_ffff, 0xffff_ffff]
    end
    tests.each_with_index.map do |test, index|
      {
        'name' => test.fetch(0), 'kind' => test.fetch(1), 'device_index' => test.fetch(2),
        'auxiliary_index' => test.fetch(3), 'stage' => 0x5200_1000 + index
      }
    end
  end

  def test_registry_header
    <<~HEADER
      /* Generated software-provider self-test registry. Do not edit. */
      #ifndef SOCGEN_TEST_REGISTRY_H
      #define SOCGEN_TEST_REGISTRY_H
      #include <stdint.h>
      #include "socgen_driver.h"
      extern const struct socgen_test_case socgen_tests[];
      extern const uint32_t socgen_test_count;
      #endif
    HEADER
  end

  def test_registry_source(ir)
    tests = selftests(ir)
    rows = tests.map do |test|
      device = test.fetch('device_index') == 0xffff_ffff ? 'UINT32_MAX' : "#{test.fetch('device_index')}u"
      auxiliary = test.fetch('auxiliary_index') == 0xffff_ffff ? 'UINT32_MAX' : "#{test.fetch('auxiliary_index')}u"
      format('  { "%s", %s, %s, %s, UINT32_C(0x%08X) }', test.fetch('name'), test.fetch('kind'),
             device, auxiliary, test.fetch('stage'))
    end
    <<~SOURCE
      /* Generated software-provider self-test registry. Do not edit. */
      #include "socgen_test_registry.h"
      const struct socgen_test_case socgen_tests[] = {
      #{rows.join(",\n")}
      };
      const uint32_t socgen_test_count = #{tests.length}u;
    SOURCE
  end

  def fixed_address(memory, label)
    address = memory.fetch('address')
    raise Error, "#{label} must have a resolved fixed address" unless address.fetch('mode') == 'fixed'
    address.fetch('value')
  end

  def unmapped_probe_address(regions, address_width)
    candidate = (1 << address_width) - 0x1000
    while candidate >= 0
      occupied = regions.any? { |region| candidate >= region.fetch('start') && candidate < region.fetch('end') }
      return candidate unless occupied
      candidate -= 0x1000
    end
    raise Error, 'cannot reserve an unmapped software probe address'
  end

  def cfg_driver_header(ir)
    name = ir.fetch('config')
    prefix = "socgen_#{name}_ocn_cfg"
    guard = "SOCGEN_#{name.upcase}_OCN_CFG_H"
    <<~HEADER
      /* Generated by tools/socgen/socgen.rb. Do not edit. */
      #ifndef #{guard}
      #define #{guard}
      #include <stdint.h>
      #include "#{name}.h"

      typedef enum {
        SOCGEN_OCN_CFG_OK = 0,
        SOCGEN_OCN_CFG_BAD_ARGUMENT = -1,
        SOCGEN_OCN_CFG_BAD_ID = -2,
        SOCGEN_OCN_CFG_BAD_VERSION = -3,
        SOCGEN_OCN_CFG_TIMEOUT = -4,
        SOCGEN_OCN_CFG_APPLY_ERROR = -5,
        SOCGEN_OCN_CFG_CANCEL_FAILED = -6
      } socgen_ocn_cfg_result_t;

      typedef struct {
        uintptr_t base;
      } #{prefix}_t;

      uint32_t #{prefix}_read(const #{prefix}_t *cfg, uint32_t offset);
      void #{prefix}_write(const #{prefix}_t *cfg, uint32_t offset, uint32_t value);
      socgen_ocn_cfg_result_t #{prefix}_probe(const #{prefix}_t *cfg);
      socgen_ocn_cfg_result_t #{prefix}_set_acl_allow(
          const #{prefix}_t *cfg, uint32_t master, uint32_t word, uint32_t value);
      socgen_ocn_cfg_result_t #{prefix}_set_qos_source(
          const #{prefix}_t *cfg, uint32_t master, uint32_t value);
      socgen_ocn_cfg_result_t #{prefix}_set_qos_target(
          const #{prefix}_t *cfg, uint32_t target, uint32_t value);
      socgen_ocn_cfg_result_t #{prefix}_set_qos_aging(
          const #{prefix}_t *cfg, uint32_t target, uint32_t value);
      socgen_ocn_cfg_result_t #{prefix}_apply(
          const #{prefix}_t *cfg, uint32_t timeout_cycles);
      socgen_ocn_cfg_result_t #{prefix}_cancel_apply(
          const #{prefix}_t *cfg, uint32_t timeout_cycles);
      void #{prefix}_resume(const #{prefix}_t *cfg);
      socgen_ocn_cfg_result_t #{prefix}_snapshot_capture(
          const #{prefix}_t *cfg, uint16_t *epoch);
      void #{prefix}_snapshot_release(const #{prefix}_t *cfg);
      #endif
    HEADER
  end

  def cfg_driver_source(ir)
    name = ir.fetch('config')
    prefix = "socgen_#{name}_ocn_cfg"
    <<~SOURCE
      /* Generated by tools/socgen/socgen.rb. Do not edit. */
      #include "#{name}_ocn_cfg.h"

      static uint32_t bit_mask(uint32_t bit) { return UINT32_C(1) << bit; }

      uint32_t #{prefix}_read(const #{prefix}_t *cfg, uint32_t offset) {
        return *(volatile const uint32_t *)(cfg->base + (uintptr_t)offset);
      }

      void #{prefix}_write(const #{prefix}_t *cfg, uint32_t offset, uint32_t value) {
        *(volatile uint32_t *)(cfg->base + (uintptr_t)offset) = value;
      }

      socgen_ocn_cfg_result_t #{prefix}_probe(const #{prefix}_t *cfg) {
        if (cfg == 0 || cfg->base == (uintptr_t)0) return SOCGEN_OCN_CFG_BAD_ARGUMENT;
        if (#{prefix}_read(cfg, SOCGEN_OCN_CFG_ID_ADDR) != SOCGEN_OCN_CFG_ID_VALUE)
          return SOCGEN_OCN_CFG_BAD_ID;
        if (#{prefix}_read(cfg, SOCGEN_OCN_CFG_VERSION_ADDR) != SOCGEN_OCN_CFG_VERSION_VALUE)
          return SOCGEN_OCN_CFG_BAD_VERSION;
        return SOCGEN_OCN_CFG_OK;
      }

      socgen_ocn_cfg_result_t #{prefix}_set_acl_allow(
          const #{prefix}_t *cfg, uint32_t master, uint32_t word, uint32_t value) {
        if (cfg == 0 || master >= SOCGEN_NUM_MASTERS || word >= SOCGEN_ACL_WORDS)
          return SOCGEN_OCN_CFG_BAD_ARGUMENT;
        #{prefix}_write(cfg, SOCGEN_OCN_CFG_ACL_ALLOW_BASE +
            (master * SOCGEN_ACL_WORDS + word) * UINT32_C(4), value);
        return SOCGEN_OCN_CFG_OK;
      }

      socgen_ocn_cfg_result_t #{prefix}_set_qos_source(
          const #{prefix}_t *cfg, uint32_t master, uint32_t value) {
        if (cfg == 0 || master >= SOCGEN_NUM_MASTERS) return SOCGEN_OCN_CFG_BAD_ARGUMENT;
        #{prefix}_write(cfg, SOCGEN_OCN_CFG_QOS_SOURCE_BASE + master * UINT32_C(4), value);
        return SOCGEN_OCN_CFG_OK;
      }

      socgen_ocn_cfg_result_t #{prefix}_set_qos_target(
          const #{prefix}_t *cfg, uint32_t target, uint32_t value) {
        if (cfg == 0 || target >= SOCGEN_NUM_TARGETS) return SOCGEN_OCN_CFG_BAD_ARGUMENT;
        #{prefix}_write(cfg, SOCGEN_OCN_CFG_QOS_TARGET_BASE + target * UINT32_C(4), value);
        return SOCGEN_OCN_CFG_OK;
      }

      socgen_ocn_cfg_result_t #{prefix}_set_qos_aging(
          const #{prefix}_t *cfg, uint32_t target, uint32_t value) {
        if (cfg == 0 || target >= SOCGEN_NUM_TARGETS) return SOCGEN_OCN_CFG_BAD_ARGUMENT;
        #{prefix}_write(cfg, SOCGEN_OCN_CFG_QOS_AGING_BASE + target * UINT32_C(4), value);
        return SOCGEN_OCN_CFG_OK;
      }

      socgen_ocn_cfg_result_t #{prefix}_apply(
          const #{prefix}_t *cfg, uint32_t timeout_cycles) {
        uint32_t control;
        uint32_t recovery_cycles = timeout_cycles;
        if (cfg == 0 || timeout_cycles == 0) return SOCGEN_OCN_CFG_BAD_ARGUMENT;
        #{prefix}_write(cfg, SOCGEN_OCN_CFG_CTRL_ADDR,
                        bit_mask(SOCGEN_OCN_CTRL_FABRIC_ENABLE_BIT) |
                        bit_mask(SOCGEN_OCN_CTRL_QUIESCE_BIT) |
                        bit_mask(SOCGEN_OCN_CTRL_CLEAR_APPLY_STATUS_BIT));
        control = bit_mask(SOCGEN_OCN_CTRL_FABRIC_ENABLE_BIT) |
                  bit_mask(SOCGEN_OCN_CTRL_QUIESCE_BIT) |
                  bit_mask(SOCGEN_OCN_CTRL_APPLY_BIT);
        #{prefix}_write(cfg, SOCGEN_OCN_CFG_CTRL_ADDR, control);
        while (timeout_cycles-- != 0) {
          uint32_t status = #{prefix}_read(cfg, SOCGEN_OCN_CFG_STATUS_ADDR);
          if ((status & bit_mask(SOCGEN_OCN_STATUS_APPLY_ERROR_BIT)) != 0)
            return SOCGEN_OCN_CFG_APPLY_ERROR;
          if ((status & bit_mask(SOCGEN_OCN_STATUS_APPLY_BIT)) == 0 &&
              (status & bit_mask(SOCGEN_OCN_STATUS_IDLE_BIT)) != 0) {
            #{prefix}_resume(cfg);
            return SOCGEN_OCN_CFG_OK;
          }
        }
        if (#{prefix}_cancel_apply(cfg, recovery_cycles) != SOCGEN_OCN_CFG_OK)
          return SOCGEN_OCN_CFG_CANCEL_FAILED;
        return SOCGEN_OCN_CFG_TIMEOUT;
      }

      socgen_ocn_cfg_result_t #{prefix}_cancel_apply(
          const #{prefix}_t *cfg, uint32_t timeout_cycles) {
        uint32_t control;
        if (cfg == 0 || timeout_cycles == 0) return SOCGEN_OCN_CFG_BAD_ARGUMENT;
        control = bit_mask(SOCGEN_OCN_CTRL_FABRIC_ENABLE_BIT) |
                  bit_mask(SOCGEN_OCN_CTRL_QUIESCE_BIT) |
                  bit_mask(SOCGEN_OCN_CTRL_CANCEL_APPLY_BIT);
        #{prefix}_write(cfg, SOCGEN_OCN_CFG_CTRL_ADDR, control);
        while (timeout_cycles-- != 0) {
          uint32_t status = #{prefix}_read(cfg, SOCGEN_OCN_CFG_STATUS_ADDR);
          if ((status & bit_mask(SOCGEN_OCN_STATUS_APPLY_BIT)) == 0 &&
              (status & bit_mask(SOCGEN_OCN_STATUS_APPLY_CANCELLED_BIT)) != 0)
            return SOCGEN_OCN_CFG_OK;
        }
        return SOCGEN_OCN_CFG_CANCEL_FAILED;
      }

      void #{prefix}_resume(const #{prefix}_t *cfg) {
        if (cfg != 0)
          #{prefix}_write(cfg, SOCGEN_OCN_CFG_CTRL_ADDR,
                          bit_mask(SOCGEN_OCN_CTRL_FABRIC_ENABLE_BIT));
      }

      socgen_ocn_cfg_result_t #{prefix}_snapshot_capture(
          const #{prefix}_t *cfg, uint16_t *epoch) {
        uint32_t status;
        if (cfg == 0 || epoch == 0) return SOCGEN_OCN_CFG_BAD_ARGUMENT;
        #{prefix}_write(cfg, SOCGEN_OCN_CFG_SNAPSHOT_CTRL_ADDR,
                        bit_mask(SOCGEN_OCN_SNAPSHOT_CAPTURE_BIT));
        status = #{prefix}_read(cfg, SOCGEN_OCN_CFG_SNAPSHOT_STATUS_ADDR);
        if ((status & bit_mask(SOCGEN_OCN_SNAPSHOT_VALID_BIT)) == 0)
          return SOCGEN_OCN_CFG_TIMEOUT;
        *epoch = (uint16_t)(status >> SOCGEN_OCN_SNAPSHOT_EPOCH_LSB);
        return SOCGEN_OCN_CFG_OK;
      }

      void #{prefix}_snapshot_release(const #{prefix}_t *cfg) {
        if (cfg != 0)
          #{prefix}_write(cfg, SOCGEN_OCN_CFG_SNAPSHOT_CTRL_ADDR,
                          bit_mask(SOCGEN_OCN_SNAPSHOT_RELEASE_BIT));
      }
    SOURCE
  end

  def abi_macros(abi)
    lines = []
    lines << format('#define SOCGEN_OCN_CFG_ABI_SCHEMA %du', abi.fetch('schema'))
    lines << format('#define SOCGEN_OCN_CFG_ADDR_WIDTH %du', abi.fetch('address_width'))
    lines << format('#define SOCGEN_OCN_CFG_DATA_WIDTH %du', abi.fetch('data_width'))
    lines << format('#define SOCGEN_OCN_CFG_ID_VALUE 0x%08Xu', abi.fetch('id_value'))
    lines << format('#define SOCGEN_OCN_CFG_VERSION_VALUE 0x%08Xu', abi.fetch('version_value'))
    abi.fetch('registers').each { |name, value| lines << format('#define SOCGEN_%s 0x%03Xu', name, value) }
    abi.fetch('fields').each { |name, value| lines << format('#define SOCGEN_%s %du', name, value) }
    lines
  end

  def macro_name(value)
    value.to_s.upcase.gsub(/[^A-Z0-9_]/, '_')
  end

  def dts_name(value)
    value.to_s.downcase.gsub(/[^a-z0-9,._+\-]/, '-')
  end

  def integer(value, label)
    return value if value.is_a?(Integer)
    Integer(value.to_s, 0)
  rescue ArgumentError, TypeError
    raise Error, "#{label} must be an integer"
  end
end
