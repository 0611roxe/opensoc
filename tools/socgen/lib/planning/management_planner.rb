# frozen_string_literal: true

# Resolves the software-accessible management window. The window is not a
# normal fabric region: an authorized ingress diverts it before ACL/QoS and
# the data-fabric quiesce gate.
module SocgenManagementPlanner
  class Error < StandardError; end

  module_function

  def plan(canonical)
    features = map(canonical.fetch('features', {}), 'features')
    cfg = map(features.fetch('runtime_config', {}), 'features.runtime_config')
    enabled = boolean(cfg.fetch('enabled', false), 'features.runtime_config.enabled')
    return disabled_contract unless enabled

    masters = canonical.fetch('masters')
    regions = canonical.fetch('regions')
    abi = canonical.fetch('configuration_abi')
    size = 1 << integer(abi.fetch('address_width'), 'configuration_abi.address_width')
    base = integer(cfg.fetch('base_address'), 'features.runtime_config.base_address')
    error('features.runtime_config.base_address must align to the ABI window') unless (base % size).zero?
    error('features.runtime_config window exceeds 32-bit address space') unless
      base >= 0 && base + size <= (1 << 32)
    requested = cfg.fetch('authorized_masters', [cfg.fetch('management_master', masters.first.fetch('name'))])
    error('features.runtime_config.authorized_masters must be a non-empty array') unless
      requested.is_a?(Array) && !requested.empty?
    names = requested.map(&:to_s)
    error('features.runtime_config.authorized_masters contains duplicates') unless names.uniq == names
    error('first management implementation supports exactly one authorized master') unless names.length == 1
    master_by_name = masters.to_h { |master| [master.fetch('name').to_s, master] }
    names.each do |name|
      master = master_by_name[name]
      error("features.runtime_config references unknown master #{name}") unless master
      error("management master #{name} must use AXI4") unless master.fetch('protocol').to_s == 'axi4'
    end
    overlap = regions.find do |region|
      start_address = integer(region.fetch('start'), "region #{region.fetch('name')}.start")
      end_address = integer(region.fetch('end'), "region #{region.fetch('name')}.end")
      base < end_address && base + size > start_address
    end
    error("management window overlaps region #{overlap.fetch('name')}") if overlap
    mask = names.reduce(0) { |value, name| value | (1 << masters.index(master_by_name.fetch(name))) }
    boot_regions = cfg.fetch('boot_regions', [])
    error('features.runtime_config.boot_regions must be an array') unless boot_regions.is_a?(Array)
    boot_names = boot_regions.map(&:to_s)
    error('features.runtime_config.boot_regions contains duplicates') unless boot_names.uniq == boot_names
    region_by_name = regions.each_with_index.to_h { |region, index| [region.fetch('name').to_s, [region, index]] }
    boot_region_mask = boot_names.reduce(0) do |value, region_name|
      entry = region_by_name[region_name]
      error("features.runtime_config references unknown boot region #{region_name}") unless entry
      region, index = entry
      access = region.fetch('access', [])
      error("management master #{names.first} cannot access boot region #{region_name}") unless
        access.include?(names.first)
      value | (1 << index)
    end
    {
      'enabled' => true,
      'base_address' => base,
      'size_bytes' => size,
      'authorized_masters' => names,
      'authorized_master_mask' => mask,
      'boot_regions' => boot_names,
      'boot_region_mask' => boot_region_mask,
      'reset_fabric_enable' => !boot_names.empty?,
      'routing' => 'ingress_pre_fabric',
      'clock_domain' => canonical.fetch('fabric').fetch('clock_domain', 'fabric'),
      'timeout_cycles' => bounded(cfg.fetch('timeout_cycles', 100_000), 1, 10_000_000,
                                  'features.runtime_config.timeout_cycles')
    }
  rescue KeyError => error
    raise Error, "management planning missing #{error.key}"
  end

  def disabled_contract
    {
      'enabled' => false, 'base_address' => 0, 'size_bytes' => 0,
      'authorized_masters' => [], 'authorized_master_mask' => 0,
      'boot_regions' => [], 'boot_region_mask' => 0, 'reset_fabric_enable' => false,
      'routing' => 'disabled', 'clock_domain' => '', 'timeout_cycles' => 0
    }
  end

  def map(value, label)
    error("#{label} must be a map") unless value.is_a?(Hash)
    value
  end

  def boolean(value, label)
    error("#{label} must be boolean") unless [true, false].include?(value)
    value
  end

  def bounded(value, minimum, maximum, label)
    number = integer(value, label)
    error("#{label} must be in #{minimum}..#{maximum}") unless number.between?(minimum, maximum)
    number
  end

  def integer(value, label)
    return value if value.is_a?(Integer)
    Integer(value.to_s, 0)
  rescue ArgumentError, TypeError
    error("#{label} must be an integer")
  end

  def error(message)
    raise Error, message
  end
end
