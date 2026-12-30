# frozen_string_literal: true

require_relative '../diagnostics'

# Internal planner view of the single supported project contract.
module SocgenProjectModel
  module_function

  def resolver_view(project)
    error("resolver requires canonical schema 2, got #{project['schema']}") unless project.fetch('schema') == 2
    peripherals = deep_copy(project.fetch('peripherals'))
    project.fetch('memories').each do |name, memory|
      next if memory.fetch('role') == 'boot'
      error("memory #{name} conflicts with peripheral #{name}") if peripherals.key?(name)
      peripherals[name] = {
        'type' => memory.fetch('type'), 'enabled' => true,
        'address' => deep_copy(memory.fetch('address')), 'irq' => { 'mode' => 'none' },
        'access' => deep_copy(memory.fetch('access')), 'size' => memory.fetch('size'),
        'clock_domain' => memory.fetch('clock_domain'), 'protocol' => 'axi4',
        'cacheable' => memory.fetch('cacheable', true),
        'provider_variant' => memory.fetch('provider_variant'),
        'parameters' => deep_copy(memory.fetch('parameters'))
      }
    end
    system = deep_copy(project.fetch('system')).merge(
      'core' => project.dig('cpu', 'provider'),
      'provider_profile' => 'registered', 'provider_backend' => 'instance_adapters'
    )
    {
      'schema' => 1, 'name' => project.fetch('name'), 'base_profile' => project.fetch('base_profile'),
      'system' => system, 'address_pools' => deep_copy(project.fetch('address_pools')),
      'islands' => deep_copy(project.fetch('islands')), 'peripherals' => peripherals
    }
  rescue KeyError => error
    error("project model is missing #{error.key}")
  end

  def deep_copy(value)
    Marshal.load(Marshal.dump(value))
  end

  def error(message)
    raise SocgenDiagnostics::Error.new(message, code: 'SOCGEN-E423', context: 'project model', hint: 'use the current project contract')
  end
end
