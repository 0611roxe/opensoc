# frozen_string_literal: true

# Cross-object semantic validation for canonical SoC data. This module is
# intentionally free of file I/O so configurations and saved canonical data
# use the same reference-closure rules.
module SocgenSemanticValidator
  class Error < StandardError; end

  module_function

  def validate!(canonical)
    config = require_hash(canonical, 'canonical configuration')
    masters = require_array(config['masters'], 'masters')
    targets = require_hash(config['targets'], 'targets')
    regions = require_array(config['regions'], 'regions')
    paths = require_array(config['paths'], 'paths')
    islands = require_array(config['islands'], 'islands')
    peripherals = require_array(config['peripherals'], 'peripherals')
    clocks = require_hash(config['clock_domains'], 'clock_domains')

    master_names = unique_names(masters, 'masters')
    target_names = targets.keys
    error('target names must be non-empty') if target_names.any? { |name| name.to_s.empty? }
    error('target names must be unique') unless target_names.uniq.length == target_names.length
    validate_indices(masters, 'masters')
    validate_indices(targets.values, 'targets')
    region_names = unique_names(regions, 'regions')
    island_names = unique_names(islands, 'islands')
    peripheral_names = unique_names(peripherals, 'peripherals')

    fabric_clock = require_hash(config['fabric'], 'fabric')['clock_domain'].to_s
    error("fabric references unknown clock domain #{fabric_clock}") if
      !fabric_clock.empty? && !clocks.key?(fabric_clock)
    masters.each { |entry| validate_endpoint_clock(entry, "master #{entry['name']}", clocks) }
    targets.each { |name, entry| validate_endpoint_clock(entry, "target #{name}", clocks) }

    ranges = regions.map do |region|
      label = "region #{region['name']}"
      target = region['target'].to_s
      error("#{label} references unknown target #{target}") unless targets.key?(target)
      access = require_array(region['access'], "#{label}.access")
      unknown = access - master_names
      error("#{label} references unknown masters #{unknown.join(',')}") unless unknown.empty?
      error("#{label}.access has duplicates") unless access.uniq.length == access.length
      start_address = integer(region['start'], "#{label}.start")
      end_address = integer(region['end'], "#{label}.end")
      error("#{label} has invalid range") unless start_address >= 0 && start_address < end_address
      validate_region_contract(region, label, end_address - start_address)
      [start_address, end_address, region['name']]
    end.sort_by(&:first)
    ranges.each_cons(2) do |left, right|
      error("regions #{left[2]} and #{right[2]} overlap") if right[0] < left[1]
    end

    path_identities = paths.map do |path|
      master = path['master'].to_s
      region_name = path['region'].to_s
      target = path['target'].to_s
      error("path #{master}->#{region_name} references unknown master") unless master_names.include?(master)
      region = regions.find { |entry| entry['name'] == region_name }
      error("path #{master}->#{region_name} references unknown region") unless region
      error("path #{master}->#{region_name} target mismatch") unless region['target'] == target
      error("path #{master}->#{region_name} is not allowed by region ACL") unless region['access'].include?(master)
      require_array(path['bridges'], "path #{master}->#{region_name}.bridges")
      [master, region_name]
    end
    error('paths have duplicate master/region identities') unless path_identities.uniq.length == path_identities.length

    islands.each do |island|
      label = "island #{island['name']}"
      error("#{label} references unknown target #{island['target']}") unless target_names.include?(island['target'])
      validate_endpoint_clock(island, label, clocks)
      members = require_array(island['peripherals'], "#{label}.peripherals")
      unknown = members - peripheral_names
      error("#{label} references unknown peripherals #{unknown.join(',')}") unless unknown.empty?
    end
    peripherals.each do |peripheral|
      error("peripheral #{peripheral['name']} references unknown island #{peripheral['island']}") unless
        island_names.include?(peripheral['island'])
    end
    validate_software(config['software'])
    true
  end

  def validate_software(value)
    software = require_hash(value, 'software')
    contract_fields = %w[xlen march mabi code_model]
    present = contract_fields.select { |field| software.key?(field) }
    return if present.empty?

    missing = contract_fields - present
    error("software architecture contract missing #{missing.join(',')}") unless missing.empty?
    xlen = integer(software['xlen'], 'software.xlen')
    error('software.xlen must be 32 or 64') unless [32, 64].include?(xlen)
    march = software['march'].to_s
    error("software.march #{march} does not match xlen #{xlen}") unless march.start_with?("rv#{xlen}")
    valid_abis = xlen == 32 ? %w[ilp32 ilp32f ilp32d] : %w[lp64 lp64f lp64d]
    error("software.mabi #{software['mabi']} is invalid for xlen #{xlen}") unless
      valid_abis.include?(software['mabi'].to_s)
    error('software.code_model must be medlow or medany') unless
      %w[medlow medany].include?(software['code_model'].to_s)
  end

  def validate_indices(entries, label)
    entries.each_with_index do |entry, index|
      next unless entry.key?('index')
      error("#{label}[#{index}] index mismatch") unless entry['index'] == index
    end
  end

  def validate_endpoint_clock(entry, label, clocks)
    clock = entry['clock_domain'].to_s
    error("#{label} references unknown clock domain #{clock}") if !clock.empty? && !clocks.key?(clock)
  end

  def validate_region_contract(region, label, window_size)
    if region.key?('attributes')
      attributes = require_hash(region['attributes'], "#{label}.attributes")
      kind = attributes['kind'].to_s
      error("#{label}.attributes.kind is invalid") unless %w[memory mmio].include?(kind)
      %w[cacheable executable idempotent].each do |field|
        error("#{label}.attributes.#{field} must be boolean") unless [true, false].include?(attributes[field])
      end
      error("#{label} MMIO cannot be cacheable") if kind == 'mmio' && attributes['cacheable'] == true
    end

    return unless region.key?('implementation')

    implementation = require_hash(region['implementation'], "#{label}.implementation")
    implemented_size = integer(implementation['implemented_size'], "#{label}.implementation.implemented_size")
    error("#{label}.implementation.implemented_size must be positive") unless implemented_size.positive?
    error("#{label}.implementation.implemented_size exceeds window") if implemented_size > window_size
    policy = implementation.fetch('out_of_capacity', '').to_s
    if implemented_size < window_size
      error("#{label}.implementation.out_of_capacity must be alias or decerr") unless %w[alias decerr].include?(policy)
    elsif !policy.empty? && !%w[none alias decerr].include?(policy)
      error("#{label}.implementation.out_of_capacity is invalid")
    end
  end

  def unique_names(entries, label)
    names = entries.map { |entry| require_hash(entry, "#{label} entry")['name'].to_s }
    error("#{label} names must be non-empty") if names.any?(&:empty?)
    error("#{label} names must be unique") unless names.uniq.length == names.length
    names
  end

  def require_hash(value, label)
    error("#{label} must be a map") unless value.is_a?(Hash)
    value
  end

  def require_array(value, label)
    error("#{label} must be an array") unless value.is_a?(Array)
    value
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
