# frozen_string_literal: true

require_relative '../diagnostics'

# Pure Core Catalog to resolved-master-contract transformation.
module SocgenCoreResolution
  module_function

  def resolve(project:, system:, catalog:)
    provider = project.fetch('schema') == 2 ? project.dig('cpu', 'provider') : system['core']
    return nil unless provider
    entry = catalog.fetch('entries')[provider]
    error("unknown core provider #{provider}") unless entry
    cpu = project.fetch('schema') == 2 ? project.fetch('cpu') : nil
    error("CPU architecture #{cpu['type']} mismatches provider #{provider}") if
      cpu && cpu.fetch('type') != entry.fetch('architecture')

    endpoint = entry.fetch('endpoint')
    checks = {
      'protocol' => ['axi4', endpoint.fetch('protocol')],
      'data width' => [system.fetch('fabric_data_width'), endpoint.fetch('data_widths')],
      'address width' => [system.fetch('address_width'), endpoint.fetch('address_widths')],
      'ID width' => [system.fetch('fabric_id_width'), endpoint.fetch('id_widths')]
    }
    checks.each do |label, (requested, supported)|
      valid = supported.is_a?(Array) ? supported.include?(requested) : supported == requested
      error("core provider #{provider} does not support #{label} #{requested}") unless valid
    end
    parameters = resolve_parameters(provider, entry.fetch('parameters'), cpu&.fetch('parameters', {}) || {})
    validate_cpu!(project, cpu, provider, entry, parameters) if cpu
    required_roles = entry.fetch('interrupt_inputs').map { |interrupt| interrupt.fetch('role') }
    unless required_roles.sort == %w[cpu_software cpu_timer plic_target].sort || required_roles.empty?
      error("core provider #{provider} has an incomplete CPU interrupt contract")
    end
    provider_modes = %w[simulation synthesis].select { |mode| entry.fetch('providers').key?(mode) }
    manifests = provider_modes.map { |mode| entry.fetch('providers').fetch(mode) }.uniq
    deep_freeze(
      'name' => 'core', 'type' => entry.fetch('architecture'), 'provider' => provider,
      'binding' => deep_copy(entry.fetch('binding')), 'endpoint' => deep_copy(endpoint),
      'reset_vector' => deep_copy(entry.fetch('reset_vector')),
      'software_profiles' => deep_copy(entry.fetch('software_profiles')),
      'interrupt_inputs' => deep_copy(entry.fetch('interrupt_inputs')),
      'error_response' => entry.fetch('error_response'),
      'parameters' => parameters, 'provider_modes' => provider_modes, 'manifests' => manifests
    )
  rescue KeyError => exception
    error("core resolution input is missing #{exception.key}")
  end

  def resolve_parameters(provider, contracts, supplied)
    unknown = supplied.keys - contracts.keys
    error("core provider #{provider} has unknown parameters: #{unknown.join(',')}") unless unknown.empty?
    contracts.to_h do |name, contract|
      value = supplied.fetch(name, contract.fetch('default'))
      error("core provider #{provider}.#{name} is not user configurable") if
        supplied.key?(name) && !contract.fetch('user_visible') && value != contract.fetch('default')
      valid = case contract.fetch('type')
              when 'integer' then value.is_a?(Integer) && value.between?(contract.fetch('min'), contract.fetch('max'))
              when 'enum' then contract.fetch('values').include?(value)
              else false
              end
      error("core provider #{provider}.#{name} is invalid") unless valid
      [name, value]
    end
  end

  def validate_cpu!(project, cpu, provider, entry, parameters)
    reset_vector = cpu.fetch('reset_vector')
    reset_contract = entry.fetch('reset_vector')
    error("CPU reset vector 0x#{format('%x', reset_vector)} violates core provider #{provider}") unless
      reset_vector.between?(reset_contract.fetch('minimum'), reset_contract.fetch('maximum')) &&
      (reset_vector % reset_contract.fetch('alignment')) == reset_contract.fetch('offset', 0)
    xlen = project.dig('software', 'xlen')
    error("software XLEN #{xlen} mismatches core provider #{provider}") unless parameters.fetch('xlen') == xlen
    march_xlen = project.dig('software', 'march').start_with?('rv64') ? 64 : 32
    error('software MARCH and XLEN disagree') unless march_xlen == xlen
    software_profile = project.fetch('software').slice('xlen', 'march', 'mabi')
    error("software ABI is unsupported by core provider #{provider}") unless
      entry.fetch('software_profiles').any? { |profile| profile.slice('xlen', 'march', 'mabi') == software_profile }
    # Domain existence is validated by the project schema. The selected
    # implementation contract is checked after provider resolution, allowing
    # an AXI ingress CDC when a CPU runs outside the fabric domain.
  end

  def deep_copy(value)
    Marshal.load(Marshal.dump(value))
  end

  def deep_freeze(value)
    case value
    when Hash then value.each { |key, item| deep_freeze(key); deep_freeze(item) }
    when Array then value.each { |item| deep_freeze(item) }
    end
    value.freeze
  end

  def error(message, code = 'SOCGEN-E426')
    raise SocgenDiagnostics::Error.new(
      message, code: code, context: 'Core Catalog resolution',
      hint: 'select a compatible Core provider, fabric width, reset vector and software ABI'
    )
  end
end
