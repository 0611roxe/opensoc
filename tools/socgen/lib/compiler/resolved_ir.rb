# frozen_string_literal: true

require 'yaml'

# Serialization and structural validation boundary for the only data model
# that formal emitters are allowed to consume. Keep this module independent of
# config loading and planning so a saved IR can be replayed without YAML input.
module SocgenResolvedIR
  class Error < StandardError; end

  SCHEMA = 2
  MINOR = 0
  REQUIRED_TOP_LEVEL = %w[
    schema ir_schema project_schema allocation_schema catalog_schema fragment_abi
    config config_schema backend pipeline fabric performance masters targets regions paths islands
    peripherals interrupts clock_domains providers software configuration_abi filelists features platform
    verification source_contract
  ].freeze

  module_function

  def build(value)
    document = string_key_copy(value)
    validate!(document)
    deep_freeze(document)
  end

  def load(path)
    build(YAML.safe_load(File.read(path), permitted_classes: [], aliases: false))
  rescue Errno::ENOENT
    raise Error, "resolved IR does not exist: #{path}"
  rescue Psych::Exception => error
    raise Error, "resolved IR YAML is invalid: #{error.message.lines.first.strip}"
  end

  def dump(value)
    YAML.dump(build(value)).sub(/\A---\s*\n/, '')
  end

  def validate!(document)
    require_hash(document, 'resolved IR')
    missing = REQUIRED_TOP_LEVEL.reject { |field| document.key?(field) }
    error("missing top-level fields: #{missing.join(', ')}") unless missing.empty?
    validate_versions(document)
    error('config must be a non-empty identifier') unless
      document['config'].to_s.match?(/\A[a-zA-Z][a-zA-Z0-9_]*\z/)
    error('backend must be non-empty') if document['backend'].to_s.empty?
    error('config_schema must be a positive integer') unless
      document['config_schema'].is_a?(Integer) && document['config_schema'].positive?

    require_hash(document['pipeline'], 'pipeline')
    %w[mode allocation_policy emitter_input].each do |field|
      error("pipeline.#{field} must be non-empty") if document.dig('pipeline', field).to_s.empty?
    end
    error('pipeline.mode must be resolved_ir_only') unless
      document.dig('pipeline', 'mode') == 'resolved_ir_only'
    error('pipeline.emitter_input must be resolved_ir') unless
      document.dig('pipeline', 'emitter_input') == 'resolved_ir'
    require_hash(document['fabric'], 'fabric')
    require_hash(document['performance'], 'performance')
    %w[islands peripherals interrupts].each { |field| require_array(document[field], field) }
    %w[clock_domains software configuration_abi features platform source_contract].each do |field|
      require_hash(document[field], field)
    end
    require_array(document.dig('source_contract', 'integration_profile_resolution'),
                  'source_contract.integration_profile_resolution')
    if document.fetch('source_contract').key?('master_implementations')
      require_array(document.dig('source_contract', 'master_implementations'),
                    'source_contract.master_implementations')
    end
    require_array(document['providers'], 'providers')
    require_hash(document['verification'], 'verification')
    require_hash(document['filelists'], 'filelists')
    unless document['backend'] == 'topology_only' && document['configuration_abi'].empty? &&
           !document.dig('features', 'runtime_config', 'enabled')
      validate_configuration_abi(document['configuration_abi'])
    end

    masters = validate_indexed(document['masters'], 'masters')
    targets = validate_indexed(document['targets'], 'targets')
    regions = validate_indexed(document['regions'], 'regions')
    paths = validate_indexed(document['paths'], 'paths', named: false)
    validate_endpoints(masters, 'master')
    validate_endpoints(targets, 'target')
    validate_regions(regions, targets)
    validate_paths(paths, masters, regions, targets)
    validate_master_access(masters, regions.length)
    validate_software(document['software'])
    true
  end

  def validate_versions(document)
    version = require_hash(document['ir_schema'], 'ir_schema')
    error('ir_schema must contain exactly major and minor') unless version.keys.sort == %w[major minor]
    major = integer(version['major'], 'ir_schema.major')
    minor = integer(version['minor'], 'ir_schema.minor')
    error("unsupported IR major #{major}") unless major == SCHEMA
    error("unsupported IR minor #{minor}") unless minor.between?(0, MINOR)
    error('schema and ir_schema.major differ') unless document['schema'] == major
    %w[project_schema allocation_schema catalog_schema fragment_abi].each do |field|
      value = document[field]
      error("#{field} must be a non-negative integer") unless value.is_a?(Integer) && value >= 0
    end
    error('project_schema must be 1 or 2') unless [1, 2].include?(document['project_schema'])
    error('allocation_schema must be 0 or 1') unless [0, 1].include?(document['allocation_schema'])
    error('catalog_schema must be 0, 1 or 2') unless [0, 1, 2].include?(document['catalog_schema'])
    error('schema-2 project requires allocation_schema 1') if
      document['project_schema'] == 2 && document['allocation_schema'] != 1
    error('schema-2 project requires a versioned Catalog schema') if
      document['project_schema'] == 2 && document['catalog_schema'].zero?
    error('fragment_abi must be 2') unless document['fragment_abi'] == 2
  end

  def validate_indexed(value, label, named: true)
    entries = require_array(value, label)
    identities = entries.map.with_index do |entry, index|
      require_hash(entry, "#{label}[#{index}]")
      error("#{label}[#{index}] index mismatch") unless entry['index'] == index
      named ? entry['name'].to_s : [entry['master'].to_s, entry['region'].to_s]
    end
    empty_identity = identities.any? do |identity|
      identity.is_a?(Array) ? identity.any?(&:empty?) : identity.empty?
    end
    error("#{label} identities must be non-empty") if empty_identity
    error("#{label} identities must be unique") unless identities.uniq.length == identities.length
    entries
  end

  def validate_endpoints(entries, kind)
    entries.each_with_index do |entry, index|
      endpoint = require_hash(entry['endpoint'], "#{kind} #{entry['name']} endpoint")
      endpoint_name = endpoint.fetch('name', entry['name']).to_s
      error("#{kind} #{entry['name']} endpoint name mismatch") unless endpoint_name == entry['name']
      if endpoint.key?('index')
        error("#{kind} #{entry['name']} endpoint index mismatch") unless endpoint['index'] == index
      end
      require_array(entry['adapter_chain'], "#{kind} #{entry['name']} adapter_chain")
      require_hash(entry['performance'], "#{kind} #{entry['name']} performance")
      next if entry['plan'].nil?

      plan = require_hash(entry['plan'], "#{kind} #{entry['name']} plan")
      error("#{kind} #{entry['name']} plan id mismatch") unless plan['id'] == entry['name']
      error("#{kind} #{entry['name']} plan index mismatch") unless plan['index'] == index
      require_hash(entry['normalized_endpoint'], "#{kind} #{entry['name']} normalized_endpoint")
    end
  end

  def validate_regions(regions, targets)
    target_by_name = targets.to_h { |target| [target['name'], target] }
    regions.each do |region|
      target = target_by_name[region['target']]
      error("region #{region['name']} references unknown target #{region['target']}") unless target
      error("region #{region['name']} target index mismatch") unless region['target_index'] == target['index']
      start_address = integer(region['start'], "region #{region['name']} start")
      end_address = integer(region['end'], "region #{region['name']} end")
      error("region #{region['name']} has invalid range") unless start_address >= 0 && start_address < end_address
      require_array(region['access'], "region #{region['name']} access")
      if region.key?('attributes')
        attributes = require_hash(region['attributes'], "region #{region['name']} attributes")
        error("region #{region['name']} attributes kind is invalid") unless
          %w[memory mmio].include?(attributes['kind'].to_s)
        %w[cacheable executable idempotent].each do |field|
          error("region #{region['name']} attributes #{field} must be boolean") unless
            [true, false].include?(attributes[field])
        end
      end
      if region.key?('implementation')
        implementation = require_hash(region['implementation'], "region #{region['name']} implementation")
        implemented_size = integer(implementation['implemented_size'],
                                   "region #{region['name']} implemented_size")
        error("region #{region['name']} implemented_size is invalid") unless
          implemented_size.positive? && implemented_size <= end_address - start_address
      end
    end
  end

  def validate_paths(paths, masters, regions, targets)
    master_by_name = masters.to_h { |entry| [entry['name'], entry] }
    region_by_name = regions.to_h { |entry| [entry['name'], entry] }
    target_by_name = targets.to_h { |entry| [entry['name'], entry] }
    paths.each do |path|
      label = "#{path['master']}->#{path['region']}"
      master = master_by_name[path['master']]
      region = region_by_name[path['region']]
      target = target_by_name[path['target']]
      error("path #{label} references unknown master #{path['master']}") unless master
      error("path #{label} references unknown region #{path['region']}") unless region
      error("path #{label} references unknown target #{path['target']}") unless target
      error("path #{label} master index mismatch") unless path['master_index'] == master['index']
      error("path #{label} region index mismatch") unless path['region_index'] == region['index']
      error("path #{label} target index mismatch") unless path['target_index'] == target['index']
      error("path #{label} region/target mismatch") unless region['target'] == target['name']
      require_array(path['bridges'], "path #{label} bridges")
    end
  end

  def validate_master_access(masters, region_count)
    masters.each do |master|
      indices = require_array(master['accessible_region_indices'],
                              "master #{master['name']} accessible_region_indices")
      error("master #{master['name']} accessible regions must be sorted and unique") unless
        indices == indices.sort.uniq
      error("master #{master['name']} accessible region index is out of range") unless
        indices.all? { |index| index.is_a?(Integer) && index.between?(0, region_count - 1) }
    end
  end

  def validate_configuration_abi(abi)
    require_hash(abi, 'configuration_abi')
    %w[schema address_width data_width id_value version_value].each do |field|
      error("configuration_abi.#{field} must be a non-negative integer") unless
        abi[field].is_a?(Integer) && abi[field] >= 0
    end
    registers = require_hash(abi['registers'], 'configuration_abi.registers')
    fields = require_hash(abi['fields'], 'configuration_abi.fields')
    error('configuration_abi.registers must not be empty') if registers.empty?
    error('configuration_abi.fields must not be empty') if fields.empty?
    error('configuration_abi register addresses must be unique') unless
      registers.values.uniq.length == registers.length
  end

  def validate_software(software)
    fields = %w[xlen march mabi code_model]
    present = fields.select { |field| software.key?(field) }
    return if present.empty?

    missing = fields - present
    error("software architecture contract missing #{missing.join(',')}") unless missing.empty?
    xlen = integer(software['xlen'], 'software.xlen')
    error('software.xlen must be 32 or 64') unless [32, 64].include?(xlen)
    error('software.march does not match software.xlen') unless software['march'].to_s.start_with?("rv#{xlen}")
    valid_abis = xlen == 32 ? %w[ilp32 ilp32f ilp32d] : %w[lp64 lp64f lp64d]
    error('software.mabi does not match software.xlen') unless valid_abis.include?(software['mabi'].to_s)
    error('software.code_model is invalid') unless %w[medlow medany].include?(software['code_model'].to_s)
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

  def string_key_copy(value)
    case value
    when Hash
      value.each_with_object({}) do |(key, entry), result|
        result[key.to_s] = string_key_copy(entry)
      end
    when Array
      value.map { |entry| string_key_copy(entry) }
    else
      value.dup
    end
  rescue TypeError
    value
  end

  def deep_freeze(value)
    case value
    when Hash
      value.each { |key, entry| deep_freeze(key); deep_freeze(entry) }
    when Array
      value.each { |entry| deep_freeze(entry) }
    end
    value.freeze
  end

  def error(message)
    raise Error, message
  end
end
