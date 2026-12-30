# frozen_string_literal: true

require_relative '../diagnostics'

# Applies whole-system requirements loaded from a platform profile. This keeps
# UART/PLIC/CLINT policy out of the project resolver and makes it versioned.
module SocgenPlatformProfileValidator
  module_function

  def validate(project:, enabled_entries:, profile:)
    roles = role_instances(enabled_entries)
    profile.fetch('required_roles').each do |role, contract|
      count = roles.fetch(role, []).length
      next if count.between?(contract.fetch('min'), contract.fetch('max'))
      fail_profile(
        "#{profile['name']} requires #{contract['min']}..#{contract['max']} #{contract['label']} instances"
      )
    end
    constraints = profile.fetch('constraints')
    peripherals = project.fetch('peripherals')
    controllers = roles.fetch('interrupt_controller', [])
    consoles = roles.fetch('console_uart', [])
    timers = roles.fetch('timer_software_interrupt', [])

    controllers.each do |name|
      protocol = peripherals.fetch(name).fetch('protocol')
      next if constraints.fetch('controller_protocols').include?(protocol)
      fail_profile("#{profile['name']} interrupt controller requires " \
                   "#{constraints['controller_protocols'].join(' or ').upcase}")
    end

    if constraints.fetch('console_interrupt_route') == 'plic_source'
      missing = consoles.select { |name| peripherals.dig(name, 'irq', 'mode') == 'none' }
      fail_profile("#{profile['name']} UART requires a PLIC source: #{missing.join(',')}", code: 'SOCGEN-E421') unless
        missing.empty?
    end

    controller = controllers.length == 1 ? peripherals.fetch(controllers.fetch(0)) : nil
    if controller && constraints.fetch('require_controller_source_capacity')
      source_count = controller.fetch('parameters').fetch('source_count', 511)
      required = enabled_entries.sum do |_name, entry|
        entry.dig('interrupts', 'role') == 'plic_source' ? entry.dig('interrupts', 'count') : 0
      end
      fail_profile("#{profile['name']} interrupt controller source_count is too small", code: 'SOCGEN-E421') if
        source_count < required
    end

    hart_count = project.dig('cpu', 'parameters', 'hart_count') || 1
    if constraints.fetch('require_timer_hart_match')
      timers.each do |name|
        timer_harts = peripherals.fetch(name).fetch('parameters').fetch('hart_count', 1)
        fail_profile('timer/software interrupt provider hart_count does not match CPU', code: 'SOCGEN-E421') unless
          timer_harts == hart_count
      end
    end
    if controller && constraints.fetch('require_controller_target_capacity')
      target_count = controller.fetch('parameters').fetch('target_count', 1)
      fail_profile('interrupt controller target_count is smaller than CPU hart_count', code: 'SOCGEN-E421') if
        target_count < hart_count
    end
    resolve_roles(roles, profile)
  end

  def resolve_roles(roles, profile)
    roles.keys.sort.to_h do |role|
      names = roles.fetch(role).sort
      resolved = { 'instances' => names }
      mode = profile.dig('required_roles', role, 'resolution') || 'none'
      resolved['primary'] = names.fetch(0) if mode == 'primary' && !names.empty?
      resolved['instance'] = names.fetch(0) if mode == 'instance' && !names.empty?
      [role, resolved]
    end
  end

  def role_instances(enabled_entries)
    enabled_entries.each_with_object(Hash.new { |hash, role| hash[role] = [] }) do |(name, entry), roles|
      entry.fetch('system_roles').each { |role| roles[role] << name }
    end
  end

  def fail_profile(message, code: 'SOCGEN-E422')
    raise SocgenDiagnostics::Error.new(
      message, code: code, context: 'platform profile validation',
      hint: 'enable compatible UART, PLIC and CLINT instances or select another platform profile'
    )
  end
end
