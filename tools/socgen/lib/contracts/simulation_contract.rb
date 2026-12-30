# frozen_string_literal: true

# Builds the immutable schema-2 simulation ABI shared by generated testbenches
# and simulator runners. All topology choices come from the resolved IR.
require_relative 'simulation_contract_validator'

module SocgenSimulationContract
  class Error < StandardError; end

  SCHEMA = 2

  module_function

  def build(ir, fragment_contracts = nil)
    resolution = ir.dig('source_contract', 'project_resolution') || {}
    fail_contract('simulation contract requires project schema 2') unless resolution['project_schema'] == 2
    fragments = fragment_contracts || resolution['fragment_contracts']
    fail_contract('simulation contract requires resolved fragment contracts') unless fragments.is_a?(Hash)
    graph = fragments.fetch('graph')
    providers = fragments.fetch('providers')
    simulation = resolution.fetch('simulation_contract')
    domains = resolution.fetch('clock_domains')
    run_mode = external_master?(fragments.fetch('master')) ? 'external_axi' : 'firmware_boot'
    external_ports = graph.fetch('external_ports').reject { |port| port['kind'] == 'bus' }
                     .sort_by { |port| port.fetch('name') }
    memory_targets = external_memory_targets(ir, resolution, providers)
    boot_target = target_for_address(ir, resolution.fetch('software_contract').fetch('image_base'))
    mailbox = mailbox_observer(ir, resolution)
    primary_uart = resolution.dig('system_roles', 'console_uart', 'primary')
    fail_contract('simulation contract lacks a primary console UART') unless primary_uart
    console_port = external_ports.find do |port|
      port.fetch('direction') == 'output' && port.fetch('owners', []).include?(primary_uart)
    end
    fail_contract("primary console #{primary_uart} lacks an output port") unless console_port

    contract = {
      'schema' => SCHEMA,
      'config' => ir.fetch('config'),
      'project_schema' => 2,
      'design' => {
        'top_module' => "socgen_#{ir.fetch('config')}_design_top",
        'simulation_top_module' => "socgen_#{ir.fetch('config')}_sim_top",
        'simulation_file' => "generated/#{ir.fetch('config')}_tb_bindings.sv",
        'filelists' => { 'design' => 'design.f', 'verilator' => 'verilator.f', 'xsim' => 'vivado.f' }
      },
      'firmware' => {
        'build_contract' => 'generated/build_contract.yaml',
        'memory_define' => 'SOCGEN_PROJECT_FIRMWARE_MEM',
        'boot_target' => boot_target,
        'image_base' => resolution.fetch('software_contract').fetch('image_base')
      },
      'clocks' => clock_contract(domains, simulation),
      'resets' => reset_contract(domains, simulation),
      'external_ports' => deep_copy(external_ports),
      'pin_connections' => deep_copy(simulation.fetch('pin_connections', [])),
      'memories' => memory_targets.map do |target|
        memory_contract(ir, resolution, target, boot_target, mailbox.fetch('target'))
      end,
      'master_expectations' => master_expectations(ir, simulation),
      'observers' => {
        'console' => { 'instance' => primary_uart, 'tx_port' => console_port.fetch('name') },
        'interrupts' => interrupt_observers(graph),
        'mailbox' => mailbox,
        'drain_targets' => memory_targets.map { |target| target.fetch('name') }.sort
      },
      'run' => {
        'mode' => run_mode,
        'error_response' => resolution.dig('master_instance', 'error_response'),
        'default_simulator' => simulation.fetch('default_simulator'),
        'seed' => simulation.fetch('seed'),
        'timeout_cycles' => simulation.fetch('timeout_cycles'),
        'reference_clock_domain' => 'fabric',
        'require_special_activity' => simulation.fetch('master_expectations', {}).any? do |name, expectation|
          name != 'core' && expectation.fetch('required', false)
        end
      },
      'result' => {
        'pass_marker' => run_mode == 'external_axi' ? 'SOCGEN_EXTERNAL_AXI_PASS' : 'SOCGEN_PROJECT_BOOT_PASS',
        'fail_marker' => run_mode == 'external_axi' ? 'SOCGEN_EXTERNAL_AXI_FAIL' : 'SOCGEN_PROJECT_BOOT_FAIL',
        'pass_value' => mailbox.fetch('pass_value'),
        'fail_value' => mailbox.fetch('fail_value')
      }
    }
    SocgenSimulationContractValidator.validate(contract, ir: ir)
  rescue KeyError => error
    fail_contract("simulation contract is missing #{error.key}")
  rescue SocgenSimulationContractValidator::Error => error
    fail_contract(error.message)
  end

  def external_master?(fragment)
    fragment.is_a?(Hash) && fragment.fetch('bus_endpoints', []).any? do |endpoint|
      endpoint['direction'] == 'external_initiator'
    end
  end

  def clock_contract(domains, simulation)
    ordered_domains(domains).map do |name, domain|
      {
        'domain' => name, 'port' => domain.fetch('clock_port'),
        'period_ns' => simulation.fetch('clock_periods_ns').fetch(name),
        'phase_ns' => simulation.fetch('clock_phases_ns').fetch(name)
      }
    end
  end

  def reset_contract(domains, simulation)
    ordered_domains(domains).map do |name, domain|
      {
        'domain' => name, 'port' => domain.fetch('reset_port'),
        'active' => domain.fetch('reset_active'),
        'release_after_reference_cycles' => simulation.fetch('reset_cycles')
      }
    end
  end

  def ordered_domains(domains)
    domains.sort_by { |name, _domain| [name == 'fabric' ? 0 : 1, name] }
  end

  def external_memory_targets(ir, resolution, providers)
    bound = resolution.fetch('instances').map { |instance| instance.fetch('target') }
    explicit = providers.values.flat_map { |fragment| fragment.fetch('external_ports') }.filter_map do |port|
      port.fetch('name').delete_prefix('target_') if port['kind'] == 'bus'
    end
    targets = ir.fetch('targets').select do |target|
      !bound.include?(target.fetch('name')) || explicit.include?(target.fetch('name'))
    end
    fail_contract('simulation contract requires at least one external memory target') if targets.empty?
    targets.sort_by { |target| target.fetch('index') }
  end

  def target_for_address(ir, address)
    regions = ir.fetch('regions').select do |region|
      address >= region.fetch('start') && address < region.fetch('end')
    end
    fail_contract(format('software image address 0x%08x does not resolve to exactly one region', address)) unless
      regions.length == 1
    regions.first.fetch('target')
  end

  def memory_contract(ir, resolution, target, boot_target, mailbox_target)
    endpoint = target.fetch('endpoint')
    regions = ir.fetch('regions').select { |region| region.fetch('target') == target.fetch('name') }
    fail_contract("external memory target #{target['name']} has no region") if regions.empty?
    size = regions.map { |region| region.fetch('end') - region.fetch('start') }.max
    role = if target.fetch('name') == boot_target
             'boot'
           elsif target.fetch('name') == mailbox_target
             'data'
           else
             'auxiliary'
           end
    domain_name = endpoint.fetch('clock_domain')
    fail_contract("external memory target #{target['name']} uses unknown domain #{domain_name}") unless
      resolution.fetch('clock_domains').key?(domain_name)
    variant = memory_variant(resolution, target, role)
    {
      'target' => target.fetch('name'), 'role' => role, 'size' => size,
      'clock_domain' => domain_name, 'protocol' => endpoint.fetch('protocol'),
      'address_width' => endpoint.fetch('address_width', ir.dig('fabric', 'address_width')),
      'data_width' => endpoint.fetch('data_width'), 'id_width' => endpoint.fetch('id_width'),
      'init' => role == 'boot' ? 'firmware' : 'zero', 'provider_variant' => variant
    }
  end

  def memory_variant(resolution, target, role)
    memories = resolution.fetch('memories')
    memory = if role == 'boot'
               matches = memories.values.select { |entry| entry.fetch('role') == 'boot' }
               fail_contract('simulation contract requires exactly one resolved boot memory') unless matches.length == 1
               matches.first
             else
               instance = resolution.fetch('instances').find do |entry|
                 entry.fetch('type') == 'axi_sram' && entry.fetch('target') == target.fetch('name')
               end
               instance && memories[instance.fetch('name')]
             end
    fail_contract("simulation memory target #{target['name']} has no provider variant") unless memory
    memory.fetch('provider_variant')
  end

  def interrupt_observers(graph)
    by_role = graph.fetch('interrupt_connections').select { |entry| entry['cpu_role'] }.to_h do |entry|
      [entry.fetch('cpu_role'), {
        'signal' => entry.fetch('signal'), 'endpoint' => entry.fetch('endpoint'),
        'signal_kind' => entry.fetch('signal_kind'), 'sources' => entry.fetch('sources', [])
      }]
    end
    %w[software timer external].each do |role|
      fail_contract("simulation contract lacks #{role} interrupt observer") unless by_role.key?(role)
    end
    by_role.keys.sort.to_h { |role| [role, by_role.fetch(role)] }
  end

  def master_expectations(ir, simulation)
    configured = simulation.fetch('master_expectations', {})
    known = ir.fetch('masters').map { |master| master.fetch('name') }
    unknown = configured.keys - known
    fail_contract("simulation expectations reference unknown master #{unknown.first}") unless unknown.empty?
    ir.fetch('masters').sort_by { |master| master.fetch('index') }.map do |master|
      name = master.fetch('name')
      expectation = configured.fetch(name, {})
      {
        'name' => name, 'index' => master.fetch('index'),
        'required' => expectation.fetch('required', false),
        'min_accepted' => expectation.fetch('min_accepted', 0),
        'min_completed' => expectation.fetch('min_completed', 0),
        'max_response_errors' => expectation.fetch('max_response_errors', 0),
        'max_decerr' => expectation.fetch('max_decerr', 0)
      }
    end
  end

  def mailbox_observer(ir, resolution)
    contract = resolution.fetch('software_contract').fetch('pass_mailbox')
    memory_name = contract.fetch('memory')
    instance = resolution.fetch('instances').find { |entry| entry.fetch('name') == memory_name }
    target_name = instance && instance.fetch('target')
    target_name ||= ir.fetch('regions').find { |region| region.fetch('name') == memory_name }&.fetch('target')
    fail_contract("mailbox memory #{memory_name} has no target") unless target_name
    {
      'memory' => memory_name, 'target' => target_name, 'offset' => contract.fetch('offset'),
      'stage_offset' => contract.fetch('offset') - 4,
      'expected_offset' => contract.fetch('offset') - 8,
      'got_offset' => contract.fetch('offset') - 12,
      'pass_value' => contract.fetch('value'), 'fail_value' => contract.fetch('fail_value')
    }
  end

  def deep_copy(value)
    Marshal.load(Marshal.dump(value))
  end

  def deep_freeze(value)
    case value
    when Hash
      value.each { |key, child| deep_freeze(key); deep_freeze(child) }
    when Array
      value.each { |child| deep_freeze(child) }
    end
    value.freeze
  end

  def fail_contract(message)
    raise Error, message
  end
end
