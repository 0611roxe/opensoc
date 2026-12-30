#!/usr/bin/env ruby
# frozen_string_literal: true

require 'fileutils'
require 'tmpdir'
require 'yaml'
require_relative '../../lib/contracts/simulation_contract_validator'

def deep_copy(value)
  Marshal.load(Marshal.dump(value))
end

def expect_error(contract, ir, label, fragment = nil, output_root: nil)
  SocgenSimulationContractValidator.validate(contract, ir: ir, output_root: output_root)
  abort "#{label} unexpectedly passed"
rescue SocgenSimulationContractValidator::Error => error
  abort "#{label} returned wrong code #{error.code}" unless error.code == 'SOCGEN-E610'
  abort "#{label} returned unhelpful diagnostic #{error.message}" if fragment && !error.message.include?(fragment)
end

contract = {
  'schema' => 2, 'config' => 'unit_soc', 'project_schema' => 2,
  'design' => {
    'top_module' => 'socgen_unit_soc_design_top',
    'simulation_top_module' => 'socgen_unit_soc_sim_top',
    'simulation_file' => 'generated/unit_soc_tb_bindings.sv',
    'filelists' => { 'design' => 'design.f', 'verilator' => 'verilator.f', 'xsim' => 'vivado.f' }
  },
  'firmware' => {
    'build_contract' => 'generated/build_contract.yaml',
    'memory_define' => 'SOCGEN_PROJECT_FIRMWARE_MEM',
    'boot_target' => 'boot_memory', 'image_base' => 0x0100_0000
  },
  'clocks' => [
    { 'domain' => 'fabric', 'port' => 'fabric_clk_i', 'period_ns' => 10, 'phase_ns' => 0 },
    { 'domain' => 'apb', 'port' => 'apb_clk_i', 'period_ns' => 14, 'phase_ns' => 3 }
  ],
  'resets' => [
    { 'domain' => 'fabric', 'port' => 'fabric_rst_ni', 'active' => 'low',
      'release_after_reference_cycles' => 12 },
    { 'domain' => 'apb', 'port' => 'apb_rst_ni', 'active' => 'low',
      'release_after_reference_cycles' => 12 }
  ],
  'external_ports' => [
    { 'name' => 'boot_addr_i', 'owners' => ['core'], 'direction' => 'input', 'width' => 32,
      'required' => true, 'default_policy' => 'reset_vector' },
    { 'name' => 'uart0_tx_o', 'owners' => ['uart0'], 'direction' => 'output', 'width' => 1 }
  ],
  'memories' => [
    { 'target' => 'boot_memory', 'role' => 'boot', 'size' => 0x40000, 'clock_domain' => 'fabric',
      'protocol' => 'axi4', 'address_width' => 32, 'data_width' => 32, 'id_width' => 5,
      'init' => 'firmware', 'provider_variant' => 'behavioral' },
    { 'target' => 'dsram', 'role' => 'data', 'size' => 0x4000, 'clock_domain' => 'fabric',
      'protocol' => 'axi4', 'address_width' => 32, 'data_width' => 32, 'id_width' => 5,
      'init' => 'zero', 'provider_variant' => 'behavioral' }
  ],
  'master_expectations' => [
    { 'name' => 'core', 'index' => 0, 'required' => true, 'min_accepted' => 1, 'min_completed' => 1,
      'max_response_errors' => 0, 'max_decerr' => 0 }
  ],
  'observers' => {
    'console' => { 'instance' => 'uart0', 'tx_port' => 'uart0_tx_o' },
    'interrupts' => %w[external software timer].to_h do |role|
      [role, { 'signal' => "#{role}_irq_o", 'endpoint' => "irq.#{role}",
               'signal_kind' => 'level', 'sources' => role == 'external' ? [1] : [] }]
    end,
    'mailbox' => {
      'memory' => 'dsram', 'target' => 'dsram', 'offset' => 0x3ff0,
      'stage_offset' => 0x3fec, 'expected_offset' => 0x3fe8, 'got_offset' => 0x3fe4,
      'pass_value' => 0x5a5a_c0de, 'fail_value' => 0xdead_c0de
    },
    'drain_targets' => %w[boot_memory dsram]
  },
  'run' => {
    'mode' => 'firmware_boot', 'error_response' => 'precise_load_access_fault',
    'default_simulator' => 'verilator', 'seed' => 1, 'timeout_cycles' => 200_000,
    'reference_clock_domain' => 'fabric', 'require_special_activity' => true
  },
  'result' => {
    'pass_marker' => 'SOCGEN_PROJECT_BOOT_PASS', 'fail_marker' => 'SOCGEN_PROJECT_BOOT_FAIL',
    'pass_value' => 0x5a5a_c0de, 'fail_value' => 0xdead_c0de
  }
}

endpoint = lambda do |name|
  { 'name' => name, 'endpoint' => { 'protocol' => 'axi4', 'address_width' => 32,
                                    'data_width' => 32, 'id_width' => 5,
                                    'clock_domain' => 'fabric' } }
end
ir = {
  'config' => 'unit_soc', 'fabric' => { 'address_width' => 32 },
  'masters' => [{ 'name' => 'core', 'index' => 0 }],
  'targets' => [endpoint.call('boot_memory'), endpoint.call('dsram')],
  'regions' => [
    { 'name' => 'isram', 'target' => 'boot_memory', 'start' => 0x0100_0000, 'end' => 0x0104_0000 },
    { 'name' => 'dsram', 'target' => 'dsram', 'start' => 0x0180_0000, 'end' => 0x0180_4000 }
  ]
}

validated = SocgenSimulationContractValidator.validate(contract, ir: ir)
abort 'validated contract is not deeply frozen' unless
  validated.frozen? && validated['design'].frozen? && validated['clocks'].frozen? && validated['clocks'][0].frozen?
abort 'validator changed its input' unless validated == contract
abort 'validator is not deterministic' unless SocgenSimulationContractValidator.validate(contract, ir: ir) == validated

# An omitted pin_connections remains compatible with older schema-2 archives.
pin_contract = deep_copy(contract)
pin_contract['external_ports'].concat([
  { 'name' => 'device_out', 'direction' => 'output', 'width' => 32 },
  { 'name' => 'device_oe', 'direction' => 'output', 'width' => 32 },
  { 'name' => 'device_in', 'direction' => 'input', 'width' => 32 }
])
pin_contract['pin_connections'] = [{ 'from' => 'device_out', 'to' => 'device_in', 'enable' => 'device_oe' }]
SocgenSimulationContractValidator.validate(pin_contract, ir: ir)
scalar_enable = deep_copy(pin_contract)
scalar_enable['pin_connections'][0]['enable'] = 'uart0_tx_o'
SocgenSimulationContractValidator.validate(scalar_enable, ir: ir)
unconditional = deep_copy(pin_contract)
unconditional['pin_connections'][0].delete('enable')
SocgenSimulationContractValidator.validate(unconditional, ir: ir)
{
  'unknown pin' => ->(c) { c['pin_connections'][0]['from'] = 'missing' },
  'wrong pin direction' => ->(c) { c['pin_connections'][0]['to'] = 'device_out' },
  'pin width mismatch' => ->(c) { c['pin_connections'][0]['from'] = 'uart0_tx_o' },
  'enable width mismatch' => ->(c) { c['external_ports'].last['width'] = 8; c['external_ports'][-3]['width'] = 8 },
  'expression injection' => ->(c) { c['pin_connections'][0]['from'] = 'device_out; $finish;' },
  'duplicate pin driver' => ->(c) { c['pin_connections'] *= 2 },
  'unknown connection field' => ->(c) { c['pin_connections'][0]['invert'] = true }
}.each do |label, mutation|
  bad = deep_copy(pin_contract)
  mutation.call(bad)
  expect_error(bad, ir, label)
end
pin_ir = deep_copy(ir)
pin_ir['source_contract'] = { 'project_resolution' => { 'simulation_contract' => { 'pin_connections' => [] } } }
expect_error(pin_contract, pin_ir, 'pin wiring differs from IR', 'differ from resolved IR')

negatives = []
mutate = lambda do |label, fragment, &block|
  candidate = deep_copy(contract)
  block.call(candidate)
  expect_error(candidate, ir, label, fragment)
  negatives << label
end
mutate.call('unknown top field', 'unknown field') { |c| c['unexpected'] = true }
mutate.call('missing schema', 'missing schema') { |c| c.delete('schema') }
mutate.call('phase outside period', 'phase_ns') { |c| c['clocks'][0]['phase_ns'] = 10 }
mutate.call('duplicate clock domain', 'duplicates') { |c| c['clocks'][1]['domain'] = 'fabric' }
mutate.call('reset domain mismatch', 'domain sets differ') { |c| c['resets'][1]['domain'] = 'other' }
mutate.call('required input policy', 'default_policy') { |c| c['external_ports'][0].delete('default_policy') }
mutate.call('duplicate external port', 'duplicates') { |c| c['external_ports'] << deep_copy(c['external_ports'][0]) }
mutate.call('zero id width', 'id_width') { |c| c['memories'][0]['id_width'] = 0 }
mutate.call('unknown memory variant', 'provider_variant') do |c|
  c['memories'][0]['provider_variant'] = 'silent_fallback'
end
mutate.call('second boot memory', 'exactly one') { |c| c['memories'][1]['role'] = 'boot'; c['memories'][1]['init'] = 'firmware' }
mutate.call('console is input', 'declared output') { |c| c['external_ports'][1]['direction'] = 'input' }
mutate.call('mailbox overflow', 'outside dsram') { |c| c['observers']['mailbox']['offset'] = 0x4000 }
mutate.call('missing timer observer', 'missing timer') { |c| c['observers']['interrupts'].delete('timer') }
mutate.call('same result markers', 'markers must differ') { |c| c['result']['fail_marker'] = c['result']['pass_marker'] }
mutate.call('invalid run mode', 'run.mode') { |c| c['run']['mode'] = 'cpu_guess' }
mutate.call('invalid error capability', 'run.error_response') { |c| c['run']['error_response'] = 'ignore' }
mutate.call('external mode with CPU trap capability', 'requires recoverable_bus_error') do |c|
  c['run']['mode'] = 'external_axi'
end
mutate.call('invalid special activity policy', 'require_special_activity') do |c|
  c['run']['require_special_activity'] = 'optional'
end
mutate.call('unsafe path', 'escapes') { |c| c['design']['filelists']['design'] = '../design.f' }
mutate.call('master minimum inversion', 'cannot exceed') do |c|
  c['master_expectations'][0]['min_completed'] = 2
end
mutate.call('master required zero', 'at least one') do |c|
  c['master_expectations'][0]['min_accepted'] = 0
  c['master_expectations'][0]['min_completed'] = 0
end
mutate.call('master index gap', 'contiguous') { |c| c['master_expectations'][0]['index'] = 1 }

width_ir = deep_copy(ir)
width_ir['targets'][0]['endpoint']['data_width'] = 64
expect_error(contract, width_ir, 'IR width mismatch', 'differs from resolved IR')
negatives << 'IR width mismatch'

Dir.mktmpdir('socgen-simulation-contract-') do |root|
  paths = contract.dig('design', 'filelists').values + [contract.dig('firmware', 'build_contract')]
  paths += %w[generated/unit_soc_design_top.sv generated/unit_soc_tb_bindings.sv
              generated/simulation_contract.yaml resolved_ir.yaml]
  paths.each do |path|
    FileUtils.mkdir_p(File.dirname(File.join(root, path)))
    File.write(File.join(root, path), "fixture\n")
  end
  File.write(File.join(root, 'lock.yaml'), YAML.dump('outputs' => paths.to_h { |path| [path, '0' * 64] }))
  SocgenSimulationContractValidator.validate(contract, ir: ir, output_root: root)
  lock = YAML.safe_load(File.read(File.join(root, 'lock.yaml')), aliases: false)
  lock['outputs'].delete('design.f')
  File.write(File.join(root, 'lock.yaml'), YAML.dump(lock))
  expect_error(contract, ir, 'unlocked filelist', 'not covered by lock.yaml', output_root: root)
  negatives << 'unlocked filelist'
end

puts "SOCGEN_SIMULATION_CONTRACT_VALIDATOR_PASS deterministic=1 frozen=1 negatives=#{negatives.length}"
