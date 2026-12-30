# frozen_string_literal: true

require 'yaml'
require_relative '../diagnostics'
require_relative 'catalog_implementation'

# Versioned software-side binding for every provider admitted by the IP
# Catalog. Drivers remain reviewed repository sources; generation only emits
# instance data and a deterministic self-test registry.
module SocgenSoftwareProviderRegistry
  ABI = 1
  COMMON_HEADER = 'software/socgen/include/socgen_driver.h'
  SELFTEST_SOURCE = 'software/socgen/src/socgen_selftest_main.c'
  SELFTEST_SUPPORT_SOURCES = [
    SELFTEST_SOURCE,
    'software/socgen/src/socgen_probe.c',
    'software/socgen/src/socgen_register.c',
  ].freeze

  MANIFEST = 'soc/software_providers.yaml'
  path = File.expand_path("../../../../#{MANIFEST}", __dir__)
  PROVIDERS = if File.file?(path)
                YAML.safe_load_file(path, permitted_classes: [], aliases: false).freeze
              else
                {}.freeze
              end

  module_function

  def fetch(name)
    provider = PROVIDERS[name]
    error("software provider #{name} has no registered driver adapter") unless provider
    deep_copy(provider.merge('provider' => name, 'abi' => ABI, 'headers' => [COMMON_HEADER]))
  end

  def resolve(instances)
    instances.sort_by { |instance| instance.fetch('name') }.map do |instance|
      software_provider = instance['software_adapter'] || instance.dig('providers', 'software')
      error("instance #{instance.fetch('name')} has no software provider") unless software_provider
      expected = fetch(software_provider)
      recorded = instance['software_binding']
      error("instance #{instance.fetch('name')} software binding differs from registry") if
        recorded && recorded != expected
      instance.merge('software' => recorded || expected)
    end
  end

  def input_paths(instances, selftest: false)
    bindings = resolve(instances).map { |instance| instance.fetch('software') }
    paths = bindings.flat_map { |binding| binding.fetch('sources') + binding.fetch('headers') }
    paths.concat(SELFTEST_SUPPORT_SOURCES) if selftest
    paths.uniq.sort
  end

  def validate_catalog!(entries)
    used = entries.values.map do |entry|
      SocgenCatalogImplementation.contract(entry).fetch('software_adapter')
    end.uniq.sort
    missing = used - PROVIDERS.keys
    stale = PROVIDERS.keys - used
    error("unregistered software providers: #{missing.join(',')}") unless missing.empty?
    error("software registry contains unused providers: #{stale.join(',')}") unless stale.empty?
    ids = PROVIDERS.values.map { |provider| provider.fetch('id') }
    error('software provider IDs must be unique and nonzero') unless ids.uniq.length == ids.length && ids.all?(&:positive?)
    true
  end

  def deep_copy(value)
    Marshal.load(Marshal.dump(value))
  end

  def error(message)
    raise SocgenDiagnostics::Error.new(
      message, code: 'SOCGEN-E428', context: 'software provider registry',
      hint: 'register a versioned driver and self-test adapter for every Catalog software provider'
    )
  end
end
