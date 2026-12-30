# frozen_string_literal: true

require 'digest'
require_relative '../diagnostics'

# Builds the immutable input-source inventory used by manifests and archive
# verification. Selection order is part of the generator contract.
module SocgenSourceInventory
  module_function

  def build(root:, software_paths:, integration_sources:, config_sources:, ip_manifests:,
            master_implementations:, provider_modes:, configuration_inputs:,
            generator_components:, reference_map: nil, adapter_catalog: nil,
            source_overrides: {}, extra_sources: [])
    paths = []
    append(paths, software_paths)
    append(paths, integration_sources)
    append(paths, config_sources)
    append(paths, ip_manifests.map { |manifest| manifest.fetch(:path) })
    append(paths, ip_manifests.flat_map { |manifest| manifest.fetch(:sources) })
    append(paths, ip_manifests.flat_map { |manifest| manifest.fetch(:profile_dependencies, []) })
    append(paths, master_implementations.flat_map do |implementation|
      provider_modes.flat_map { |mode| implementation.fetch('sources').fetch(mode) } +
        implementation.fetch('dependencies')
    end)
    append(paths, [reference_map].compact)
    append(paths, [adapter_catalog].compact)
    append(paths, configuration_inputs)
    append(paths, generator_components)
    append(paths, extra_sources)

    digests = paths.to_h do |path|
      source = source_overrides.fetch(path, File.join(root, path))
      error("source does not exist: #{path}") unless File.file?(source)
      [path, Digest::SHA256.file(source).hexdigest]
    end
    deep_freeze('paths' => paths, 'digests' => digests)
  rescue KeyError => exception
    error("source inventory is missing #{exception.key}")
  end

  def append(destination, values)
    error('source inventory group must be an array') unless values.is_a?(Array)
    values.each do |path|
      error("source inventory path must be repository-relative: #{path.inspect}") unless valid_path?(path)
      destination << path unless destination.include?(path)
    end
  end

  def valid_path?(path)
    return false unless path.is_a?(String) && !path.empty? && !path.start_with?('/')
    !path.split('/').include?('..')
  end

  def deep_freeze(value)
    case value
    when Hash then value.each { |key, child| deep_freeze(key); deep_freeze(child) }
    when Array then value.each { |child| deep_freeze(child) }
    end
    value.freeze
  end

  def error(message)
    raise SocgenDiagnostics::Error.new(
      message, code: 'SOCGEN-E701', context: 'generator source inventory',
      hint: 'declare repository-relative, existing sources through one versioned input contract'
    )
  end
end
