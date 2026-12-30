# frozen_string_literal: true

require_relative '../diagnostics'

module SocgenProviderResolver
  MODES = %w[synthesis simulation].freeze

  module_function

  def modes(config)
    value = config.fetch('provider_modes', ['simulation'])
    unless value.is_a?(Array) && !value.empty?
      error('provider_modes is empty or invalid')
    end
    parsed = value.map(&:to_s)
    error('provider_modes is empty or invalid') unless parsed.all? { |mode| MODES.include?(mode) }
    error('provider_modes has duplicates') unless parsed.uniq.length == parsed.length
    parsed.freeze
  end

  def resolve_master_implementations(masters:, manifests:, modes:, address_width:)
    providers = manifests.filter_map do |manifest|
      implementation = manifest[:master_implementation]
      [manifest.fetch(:name), implementation] if implementation
    end.to_h
    managed_master_names = providers.values.flat_map { |provider| provider.fetch(:compatible_masters) }.uniq
    missing = masters.select do |master|
      managed_master_names.include?(master.fetch('name').to_s) && !master.key?('implementation')
    end
    error("masters require an explicit implementation: #{missing.map { |master| master.fetch('name') }.join(', ')}") unless
      missing.empty?
    requested = masters.select { |master| master.key?('implementation') }
    return [].freeze if requested.empty? && providers.empty?

    results = requested.map do |master|
      master_name = master.fetch('name').to_s
      provider_name = master.fetch('implementation').to_s
      error("master #{master_name} implementation is empty") if provider_name.empty?
      provider = providers[provider_name]
      error("master #{master_name} implementation #{provider_name} is undefined") unless provider
      error("master #{master_name} is unsupported by implementation #{provider_name}") unless
        provider.fetch(:compatible_masters).include?(master_name)
      check_contract(master_name, provider_name, 'protocol', master.fetch('protocol').to_s,
                     provider.fetch(:protocol))
      check_contract(master_name, provider_name, 'data width', integer(master.fetch('data_width')),
                     provider.fetch(:data_width))
      check_contract(master_name, provider_name, 'address width', integer(address_width),
                     provider.fetch(:address_width))
      check_contract(master_name, provider_name, 'ID width', integer(master.fetch('id_width')),
                     provider.fetch(:id_width))
      check_contract(master_name, provider_name, 'clock domain', master.fetch('clock_domain').to_s,
                     provider.fetch(:clock_domain))
      missing_modes = modes - provider.fetch(:modes)
      error("master #{master_name} implementation #{provider_name} does not support #{missing_modes.join(', ')}") unless
        missing_modes.empty?

      sources_by_mode = MODES.to_h do |mode|
        sources = provider.fetch(:source_groups)
                          .select { |group| group.fetch(:compile) == 'both' || group.fetch(:compile) == mode }
                          .flat_map { |group| group.fetch(:files) }.uniq
        [mode, sources.freeze]
      end
      audit_provider!(provider_name, provider, sources_by_mode, modes)
      {
        'master' => master_name,
        'provider' => provider_name,
        'top_module' => provider.fetch(:top_module),
        'wrapper_module' => provider.fetch(:wrapper_module),
        'protocol' => provider.fetch(:protocol),
        'data_width' => provider.fetch(:data_width),
        'address_width' => provider.fetch(:address_width),
        'id_width' => provider.fetch(:id_width),
        'clock_domain' => provider.fetch(:clock_domain),
        'reset_polarity' => provider.fetch(:reset_polarity),
        'modes' => provider.fetch(:modes),
        'capabilities' => provider.fetch(:capabilities),
        'defines' => provider.fetch(:defines).transform_keys(&:to_s),
        'sources' => sources_by_mode.transform_keys(&:to_s),
        'dependencies' => provider.fetch(:dependencies),
        'manifest' => provider.fetch(:manifest_path),
        'integration' => provider[:integration],
        'configuration' => provider[:configuration]
      }
    end
    duplicate_masters = results.group_by { |entry| entry.fetch('master') }.select { |_name, entries| entries.length > 1 }
    error("masters have multiple implementation providers: #{duplicate_masters.keys.join(', ')}") unless duplicate_masters.empty?
    deep_freeze(results)
  end

  def check_contract(master_name, provider_name, field, requested, provided)
    return if requested == provided

    error("master #{master_name} #{field} #{requested.inspect} mismatches implementation " \
          "#{provider_name} #{provided.inspect}")
  end

  def audit_provider!(name, provider, sources_by_mode, requested_modes)
    selected_sources = requested_modes.flat_map { |mode| sources_by_mode.fetch(mode) }.uniq
    text_by_source = selected_sources.to_h { |path| [path, File.read(File.join(provider.fetch(:root), path))] }
    source_text = text_by_source.values.join("\n")
    provider.fetch(:required_tokens).each do |token|
      error("implementation #{name} required token is absent: #{token}") unless source_text.include?(token)
    end
    provider.fetch(:forbidden_tokens).each do |token|
      offenders = text_by_source.filter_map { |path, text| path if text.include?(token) }
      error("implementation #{name} contains forbidden token #{token}: #{offenders.join(', ')}") unless offenders.empty?
    end

    top = provider.fetch(:top_module)
    wrapper = provider.fetch(:wrapper_module)
    top_count = count_module_definitions(text_by_source, top)
    wrapper_count = count_module_definitions(text_by_source, wrapper)
    error("implementation #{name} must define #{top} exactly once, found #{top_count}") unless top_count == 1
    error("implementation #{name} must define #{wrapper} exactly once, found #{wrapper_count}") unless wrapper_count == 1
    requested_modes.each do |mode|
      error("implementation #{name} #{mode} source closure is empty") if sources_by_mode.fetch(mode).empty?
    end
  end

  def count_module_definitions(text_by_source, module_name)
    pattern = /\bmodule\s+(?:automatic\s+)?#{Regexp.escape(module_name)}\b/
    text_by_source.values.sum { |text| text.scan(pattern).length }
  end

  def integer(value)
    return value if value.is_a?(Integer)

    Integer(value.to_s, 0)
  rescue ArgumentError, TypeError
    error("provider contract integer is invalid: #{value.inspect}")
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
    raise SocgenDiagnostics::Error.new(message, code: 'SOCGEN-E310', context: 'provider resolution')
  end
end
