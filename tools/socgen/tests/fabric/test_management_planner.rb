#!/usr/bin/env ruby
# frozen_string_literal: true

require_relative '../../lib/planning/management_planner'

base = {
  'features' => {
    'runtime_config' => {
      'enabled' => true, 'base_address' => 0x1000_0000,
      'authorized_masters' => ['core'], 'boot_regions' => ['ram'], 'timeout_cycles' => 4096
    }
  },
  'fabric' => { 'clock_domain' => 'axi' },
  'configuration_abi' => { 'address_width' => 13 },
  'masters' => [
    { 'name' => 'core', 'protocol' => 'axi4' },
    { 'name' => 'dma', 'protocol' => 'ahb_lite' }
  ],
  'regions' => [
    { 'name' => 'ram', 'start' => 0x0100_0000, 'end' => 0x0200_0000, 'access' => ['core'] }
  ]
}
plan = SocgenManagementPlanner.plan(base)
abort 'management window mismatch' unless plan['base_address'] == 0x1000_0000 && plan['size_bytes'] == 8192
abort 'management authorization mismatch' unless plan['authorized_master_mask'] == 1 &&
  plan['routing'] == 'ingress_pre_fabric'
abort 'management boot policy mismatch' unless plan['boot_regions'] == ['ram'] &&
  plan['boot_region_mask'] == 1 && plan['reset_fabric_enable'] == true

disabled = Marshal.load(Marshal.dump(base))
disabled['features']['runtime_config']['enabled'] = false
abort 'disabled management contract mismatch' if SocgenManagementPlanner.plan(disabled)['enabled']

negative_cases = {
  'unaligned' => lambda { |value| value['features']['runtime_config']['base_address'] += 4 },
  'overlap' => lambda { |value| value['features']['runtime_config']['base_address'] = 0x0100_0000 },
  'unknown_master' => lambda { |value| value['features']['runtime_config']['authorized_masters'] = ['ghost'] },
  'ahb_master' => lambda { |value| value['features']['runtime_config']['authorized_masters'] = ['dma'] },
  'duplicate_master' => lambda { |value| value['features']['runtime_config']['authorized_masters'] = %w[core core] },
  'multiple_master' => lambda do |value|
    value['masters'] << { 'name' => 'debug', 'protocol' => 'axi4' }
    value['features']['runtime_config']['authorized_masters'] = %w[core debug]
  end,
  'timeout' => lambda { |value| value['features']['runtime_config']['timeout_cycles'] = 0 },
  'unknown_boot_region' => lambda { |value| value['features']['runtime_config']['boot_regions'] = ['ghost'] },
  'unauthorized_boot_region' => lambda do |value|
    value['regions'] << { 'name' => 'dma_ram', 'start' => 0x0200_0000, 'end' => 0x0210_0000,
                          'access' => ['dma'] }
    value['features']['runtime_config']['boot_regions'] = ['dma_ram']
  end
}
negative_cases.each do |label, mutation|
  invalid = Marshal.load(Marshal.dump(base))
  mutation.call(invalid)
  begin
    SocgenManagementPlanner.plan(invalid)
    abort "management negative #{label} unexpectedly passed"
  rescue SocgenManagementPlanner::Error
    nil
  end
end

puts "SOCGEN_MANAGEMENT_PLANNER_PASS enabled=1 disabled=1 negatives=#{negative_cases.length}"
