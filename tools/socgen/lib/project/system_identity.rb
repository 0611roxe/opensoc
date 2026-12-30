# frozen_string_literal: true

require 'digest'
require 'json'
require_relative '../diagnostics'

# Builds the software-visible SoC identity from functional, path-independent
# resolved data. The digest deliberately excludes simulation policy, source
# paths, archive provenance and the computed identity words themselves.
module SocgenSystemIdentity
  SCHEMA = 1
  COMPUTED_PARAMETERS = %w[
    chip_id soc_version config_hash_lo config_hash_hi boot_addr_lo boot_addr_hi
  ].freeze

  module_function

  def build(project:, model:, provider_instances:, system_roles:)
    identity = project.fetch('identity')
    identity_name = system_roles.dig('system_identity', 'instance')
    fail_identity('simple SoC requires exactly one resolved system_identity instance') unless identity_name
    boot_address = project.dig('cpu', 'reset_vector')
    fail_identity('project CPU reset_vector is missing') unless boot_address.is_a?(Integer)

    payload = {
      'identity_schema' => SCHEMA,
      'project' => hardware_project(project),
      'fabric' => copy(model.fetch('fabric')),
      'masters' => copy(model.fetch('masters')),
      'targets' => copy(model.fetch('targets')),
      'regions' => copy(model.fetch('regions')),
      'islands' => copy(model.fetch('islands')),
      'interrupts' => copy(model.fetch('interrupts')),
      'clock_domains' => copy(model.fetch('clock_domains')),
      'providers' => provider_instances.map do |instance|
        provider_identity(instance, identity_name)
      end.sort_by { |instance| instance.fetch('name') }
    }
    sha256 = Digest::SHA256.hexdigest(JSON.generate(canonical(payload)))
    low64 = sha256[-16, 16]
    result = {
      'schema' => SCHEMA,
      'instance' => identity_name,
      'chip_id' => uint32(identity.fetch('chip_id'), 'chip_id'),
      'soc_version' => uint32(identity.fetch('soc_version'), 'soc_version'),
      'config_sha256' => sha256,
      'config_hash_lo' => low64[-8, 8].to_i(16),
      'config_hash_hi' => low64[0, 8].to_i(16),
      'boot_address' => boot_address,
      'boot_addr_lo' => boot_address & 0xffff_ffff,
      'boot_addr_hi' => (boot_address >> 32) & 0xffff_ffff
    }
    deep_freeze(result)
  rescue KeyError => error
    fail_identity("identity input is missing #{error.key}")
  end

  def parameters(identity)
    COMPUTED_PARAMETERS.to_h { |field| [field, identity.fetch(field)] }
  end

  def hardware_project(project)
    copy(project.reject { |key, _value| %w[software simulation preset_provenance].include?(key) })
  end

  def provider_identity(instance, identity_name)
    fields = %w[
      name type provider provider_variant target protocol clock_domain base size source_bundle
      software_adapter binding providers clock_bindings reset_bindings irq_sources island local_index aliases
    ]
    result = instance.select { |key, _value| fields.include?(key) }
    parameters = copy(instance.fetch('parameters', {}))
    COMPUTED_PARAMETERS.each { |field| parameters.delete(field) } if instance.fetch('name') == identity_name
    result.merge('parameters' => parameters)
  end

  def canonical(value)
    case value
    when Hash then value.keys.sort.to_h { |key| [key.to_s, canonical(value.fetch(key))] }
    when Array then value.map { |entry| canonical(entry) }
    else value
    end
  end

  def copy(value)
    Marshal.load(Marshal.dump(value))
  end

  def uint32(value, label)
    fail_identity("#{label} must fit 32 bits") unless value.is_a?(Integer) && value.between?(0, 0xffff_ffff)
    value
  end

  def deep_freeze(value)
    case value
    when Hash then value.each { |key, child| deep_freeze(key); deep_freeze(child) }
    when Array then value.each { |child| deep_freeze(child) }
    end
    value.freeze
  end

  def fail_identity(message)
    raise SocgenDiagnostics::Error.new(
      message, code: 'SOCGEN-E429', context: 'system identity',
      hint: 'declare one system_identity provider and a fixed 32-bit chip_id/soc_version'
    )
  end
end
