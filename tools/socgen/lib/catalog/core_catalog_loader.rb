# frozen_string_literal: true

require 'yaml'
require_relative '../diagnostics'

# Strict catalog for initiator/core providers. It is intentionally separate
# from the target IP catalog because cores do not own address windows or
# produce PLIC source interrupts.
module SocgenCoreCatalogLoader
  SCHEMA_KEYS = %w[
    schema kind catalog_version entry_schema entry_versions protocols data_widths address_widths
    id_widths interrupt_roles provider_adapters provider_modes error_response_modes
  ].freeze
  ENTRY_KEYS = %w[
    schema kind type version architecture endpoint reset_vector software_profiles interrupt_inputs error_response binding providers parameters
  ].freeze
  ENDPOINT_KEYS = %w[protocol data_widths address_widths id_widths].freeze
  INTERRUPT_KEYS = %w[name role count_per_hart].freeze
  BINDING_KEYS = %w[adapter abi].freeze
  PARAMETER_KEYS = %w[type default min max values user_visible].freeze
  RESET_VECTOR_KEYS = %w[minimum maximum alignment].freeze
  SOFTWARE_PROFILE_KEYS = %w[xlen march mabi].freeze
  IDENTIFIER = /\A[a-z][a-z0-9_]*\z/

  module_function

  def load(root)
    schema_path = File.join(root, 'core_schema.yaml')
    schema = yaml(schema_path, 'core catalog schema')
    exact(schema, SCHEMA_KEYS, 'core catalog schema')
    error('unsupported core catalog schema') unless
      schema['schema'] == 1 && schema['kind'] == 'socgen_core_catalog_schema' &&
      schema['catalog_version'] == 1 && schema['entry_schema'] == 1 && schema['entry_versions'] == [1]
    %w[protocols interrupt_roles provider_adapters provider_modes error_response_modes].each do |field|
      identifiers(schema[field], "core catalog schema.#{field}")
    end
    %w[data_widths address_widths id_widths].each do |field|
      integers(schema[field], "core catalog schema.#{field}")
    end

    entries = {}
    Dir.glob(File.join(root, 'cores', '*.yaml')).sort.each do |path|
      entry = yaml(path, 'core catalog entry')
      validate_entry(entry, schema, path)
      type = entry.fetch('type')
      error("duplicate core type #{type}", context: path) if entries.key?(type)
      entries[type] = entry
    end
    error('core catalog contains no entries', context: root) if entries.empty?
    deep_freeze(
      'schema' => 1, 'kind' => 'socgen_core_catalog',
      'catalog_version' => schema.fetch('catalog_version'), 'entries' => entries.sort.to_h
    )
  rescue Errno::ENOENT, Errno::EACCES => exception
    error("core catalog cannot be read: #{exception.message}", context: root)
  end

  def validate_entry(entry, schema, path)
    label = "core catalog entry #{File.basename(path)}"
    exact(entry, ENTRY_KEYS, label)
    error('core entry schema/version mismatch', context: label) unless
      entry['schema'] == schema['entry_schema'] && schema['entry_versions'].include?(entry['version'])
    error('core entry kind must be core', context: label) unless entry['kind'] == 'core'
    identifier(entry['type'], "#{label}.type")
    error('core type must match filename', context: label) unless
      entry['type'] == File.basename(path, '.yaml')
    identifier(entry['architecture'], "#{label}.architecture")

    endpoint = entry['endpoint']
    exact(endpoint, ENDPOINT_KEYS, "#{label}.endpoint")
    member(endpoint['protocol'], schema['protocols'], "#{label}.endpoint.protocol")
    %w[data_widths address_widths id_widths].each do |field|
      integers(endpoint[field], "#{label}.endpoint.#{field}")
      unknown = endpoint[field] - schema[field]
      error("unsupported #{field}: #{unknown.join(',')}", context: label) unless unknown.empty?
    end

    reset_vector = entry['reset_vector']
    exact(reset_vector, RESET_VECTOR_KEYS, "#{label}.reset_vector", optional: ['offset'])
    minimum = reset_vector['minimum']
    maximum = reset_vector['maximum']
    alignment = reset_vector['alignment']
    error('reset vector range must use non-negative integers', context: label) unless
      [minimum, maximum].all? { |value| value.is_a?(Integer) && value >= 0 }
    error('reset vector range is invalid', context: label) unless minimum <= maximum
    error('reset vector alignment must be a positive power of two', context: label) unless
      alignment.is_a?(Integer) && alignment.positive? && (alignment & (alignment - 1)).zero?
    offset = reset_vector.fetch('offset', 0)
    error('reset vector offset must be within alignment', context: label) unless
      offset.is_a?(Integer) && offset.between?(0, alignment - 1)
    max_address = (1 << endpoint.fetch('address_widths').max) - 1
    error('reset vector range exceeds endpoint address width', context: label) if maximum > max_address

    profiles = entry['software_profiles']
    error('software_profiles must be a non-empty array', context: label) unless
      profiles.is_a?(Array) && !profiles.empty?
    profiles.each_with_index do |profile, index|
      profile_label = "#{label}.software_profiles[#{index}]"
      exact(profile, SOFTWARE_PROFILE_KEYS, profile_label, optional: %w[startup sources])
      if profile.key?('startup')
        source_path(profile['startup'], "#{profile_label}.startup")
      end
      if profile.key?('sources')
        sources = profile['sources']
        error('software sources must be a non-empty unique array', context: profile_label) unless
          sources.is_a?(Array) && !sources.empty? && sources.uniq.length == sources.length
        sources.each { |path| source_path(path, "#{profile_label}.sources") }
      end
      error('software profile XLEN must be 32 or 64', context: profile_label) unless [32, 64].include?(profile['xlen'])
      error('software profile MARCH must match XLEN', context: profile_label) unless
        profile['march'].is_a?(String) && profile['march'].start_with?("rv#{profile['xlen']}")
      error('software profile MABI must be a non-empty string', context: profile_label) unless
        profile['mabi'].is_a?(String) && !profile['mabi'].empty?
    end
    error('software profile XLEN values have duplicates', context: label) unless
      profiles.map { |profile| profile.fetch('xlen') }.uniq.length == profiles.length

    interrupts = entry['interrupt_inputs']
    error('interrupt_inputs must be an array', context: label) unless interrupts.is_a?(Array)
    names = interrupts.map.with_index do |interrupt, index|
      field = "#{label}.interrupt_inputs[#{index}]"
      exact(interrupt, INTERRUPT_KEYS, field)
      identifier(interrupt['name'], "#{field}.name")
      member(interrupt['role'], schema['interrupt_roles'], "#{field}.role")
      positive_integer(interrupt['count_per_hart'], "#{field}.count_per_hart")
      interrupt['name']
    end
    error('interrupt input names have duplicates', context: label) unless names.uniq.length == names.length
    member(entry['error_response'], schema['error_response_modes'], "#{label}.error_response")

    binding = entry['binding']
    exact(binding, BINDING_KEYS, "#{label}.binding")
    member(binding['adapter'], schema['provider_adapters'], "#{label}.binding.adapter")
    positive_integer(binding['abi'], "#{label}.binding.abi")

    providers = entry['providers']
    error('providers must be a map', context: label) unless providers.is_a?(Hash)
    unknown_modes = providers.keys - schema['provider_modes']
    error("unknown provider modes: #{unknown_modes.join(',')}", context: label) unless unknown_modes.empty?
    providers.each do |mode, manifest|
      error("provider #{mode} manifest must be a repository-relative YAML path", context: label) unless
        manifest.is_a?(String) && !manifest.start_with?('/') && manifest.end_with?('.yaml') &&
        !manifest.split('/').include?('..')
    end

    parameters = entry['parameters']
    error('parameters must be a map', context: label) unless parameters.is_a?(Hash)
    parameters.each do |name, contract|
      identifier(name, "#{label}.parameters key")
      error('parameter contract must be a map', context: label) unless contract.is_a?(Hash)
      unknown = contract.keys - PARAMETER_KEYS
      error("unknown parameter fields: #{unknown.join(',')}", context: name) unless unknown.empty?
      error('parameter contract is incomplete', context: name) unless
        %w[type default user_visible].all? { |field| contract.key?(field) }
      error('parameter user_visible must be boolean', context: name) unless [true, false].include?(contract['user_visible'])
      validate_parameter(contract, name)
    end
    xlen_contract = parameters['xlen']
    supported_xlens = xlen_contract && xlen_contract.fetch('values', [xlen_contract['default']])
    error('software profile XLEN differs from core xlen parameter', context: label) unless
      supported_xlens && profiles.map { |profile| profile.fetch('xlen') }.sort == supported_xlens.sort
  end

  def validate_parameter(contract, name)
    case contract['type']
    when 'integer'
      error('integer parameter requires min/max', context: name) unless %w[min max].all? { |field| contract[field].is_a?(Integer) }
      error('integer parameter default is outside min/max', context: name) unless
        contract['default'].is_a?(Integer) && contract['default'].between?(contract['min'], contract['max'])
    when 'enum'
      values = contract['values']
      error('enum parameter values are invalid', context: name) unless
        values.is_a?(Array) && !values.empty? && values.uniq.length == values.length && values.include?(contract['default'])
    else
      error("unsupported parameter type #{contract['type']}", context: name)
    end
  end

  def yaml(path, label)
    value = YAML.safe_load(File.read(path), permitted_classes: [], aliases: false)
    error("#{label} must be a map", context: path) unless value.is_a?(Hash)
    value
  rescue Psych::Exception => exception
    error("#{label} YAML is invalid: #{exception.message}", context: path)
  end

  def exact(value, keys, context, optional: [])
    error('value must be a map', context: context) unless value.is_a?(Hash)
    unknown = value.keys - keys - optional
    missing = keys - value.keys
    error("unknown fields: #{unknown.join(',')}", context: context) unless unknown.empty?
    error("missing fields: #{missing.join(',')}", context: context) unless missing.empty?
  end

  def identifier(value, context)
    error('value must be a lowercase identifier', context: context) unless value.is_a?(String) && value.match?(IDENTIFIER)
  end

  def source_path(value, context)
    error('software source must be a repository-relative path', context: context) unless
      value.is_a?(String) && !value.empty? && !value.start_with?('/') &&
      !value.split('/').include?('..')
  end

  def identifiers(value, context)
    error('value must be a non-empty array', context: context) unless value.is_a?(Array) && !value.empty?
    value.each { |entry| identifier(entry, context) }
    error('array contains duplicates', context: context) unless value.uniq.length == value.length
  end

  def integers(value, context)
    error('value must be a non-empty integer array', context: context) unless
      value.is_a?(Array) && !value.empty? && value.all? { |entry| entry.is_a?(Integer) && entry >= 0 }
    error('array contains duplicates', context: context) unless value.uniq.length == value.length
  end

  def positive_integer(value, context)
    error('value must be a positive integer', context: context) unless value.is_a?(Integer) && value.positive?
  end

  def member(value, allowed, context)
    error("unsupported value #{value.inspect}", context: context) unless allowed.include?(value)
  end

  def deep_freeze(value)
    case value
    when Hash then value.each { |key, child| deep_freeze(key); deep_freeze(child) }
    when Array then value.each { |child| deep_freeze(child) }
    end
    value.freeze
  end

  def error(message, context: 'core catalog')
    raise SocgenDiagnostics::Error.new(
      message, code: 'SOCGEN-E426', context: context,
      hint: 'fix the versioned core Catalog entry or select a compatible CPU provider'
    )
  end
end
