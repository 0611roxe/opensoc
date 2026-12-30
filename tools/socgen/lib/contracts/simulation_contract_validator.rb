# frozen_string_literal: true

require 'pathname'
require_relative '../diagnostics'

# Strict validator for the generated schema-2 simulation ABI. The generator,
# simulator runners and archived-output verifier share this implementation.
module SocgenSimulationContractValidator
  class Error < SocgenDiagnostics::Error
    def initialize(message, context: 'simulation contract', hint: nil)
      super(message, code: 'SOCGEN-E610', context: context,
            hint: hint || 'regenerate the project from a valid schema-2 configuration')
    end
  end

  SCHEMA = 2
  IDENTIFIER = /\A[a-zA-Z_][a-zA-Z0-9_]*\z/
  PATH = /\A[a-zA-Z0-9_.\/-]+\z/
  DEFAULT_POLICIES = %w[idle_low idle_high clock_100ns reset_vector].freeze

  module_function

  def validate(contract, ir: nil, output_root: nil, locked_outputs: nil)
    exact_hash(contract, 'contract',
               %w[schema config project_schema design firmware clocks resets external_ports memories master_expectations observers run result],
               %w[pin_connections])
    integer(contract['schema'], 'schema', minimum: SCHEMA, maximum: SCHEMA)
    integer(contract['project_schema'], 'project_schema', minimum: 2, maximum: 2)
    identifier(contract['config'], 'config')
    validate_design(contract.fetch('design'))
    validate_firmware(contract.fetch('firmware'))
    clocks = validate_clocks(contract.fetch('clocks'))
    validate_resets(contract.fetch('resets'), clocks)
    validate_external_ports(contract.fetch('external_ports'))
    validate_pin_connections(contract.fetch('pin_connections', []), contract.fetch('external_ports'))
    memories = validate_memories(contract.fetch('memories'), clocks)
    validate_master_expectations(contract.fetch('master_expectations'))
    validate_observers(contract.fetch('observers'), memories, contract.fetch('external_ports'))
    validate_run(contract.fetch('run'), clocks)
    validate_result(contract.fetch('result'), contract.dig('observers', 'mailbox'))
    validate_ir(contract, ir) if ir
    validate_output(contract, output_root, locked_outputs) if output_root || locked_outputs
    deep_freeze(deep_copy(contract))
  rescue KeyError => error
    fail_contract("missing required field #{error.key}")
  end

  def validate_design(value)
    exact_hash(value, 'design', %w[top_module simulation_top_module simulation_file filelists])
    identifier(value['top_module'], 'design.top_module')
    identifier(value['simulation_top_module'], 'design.simulation_top_module')
    relative_path(value['simulation_file'], 'design.simulation_file')
    filelists = value['filelists']
    exact_hash(filelists, 'design.filelists', %w[design verilator xsim])
    filelists.each { |name, path| relative_path(path, "design.filelists.#{name}", suffix: '.f') }
  end

  def validate_firmware(value)
    exact_hash(value, 'firmware', %w[build_contract memory_define boot_target image_base])
    relative_path(value['build_contract'], 'firmware.build_contract', suffix: '.yaml')
    identifier(value['memory_define'], 'firmware.memory_define')
    identifier(value['boot_target'], 'firmware.boot_target')
    integer(value['image_base'], 'firmware.image_base', minimum: 0, maximum: 0xffff_ffff)
  end

  def validate_clocks(values)
    nonempty_array(values, 'clocks')
    domains = values.map.with_index do |clock, index|
      path = "clocks[#{index}]"
      exact_hash(clock, path, %w[domain port period_ns phase_ns])
      identifier(clock['domain'], "#{path}.domain")
      identifier(clock['port'], "#{path}.port")
      integer(clock['period_ns'], "#{path}.period_ns", minimum: 2)
      integer(clock['phase_ns'], "#{path}.phase_ns", minimum: 0,
              maximum: clock.fetch('period_ns') - 1)
      clock['domain']
    end
    unique(domains, 'clock domains')
    unique(values.map { |clock| clock['port'] }, 'clock ports')
    domains
  end

  def validate_resets(values, clock_domains)
    nonempty_array(values, 'resets')
    domains = values.map.with_index do |reset, index|
      path = "resets[#{index}]"
      exact_hash(reset, path, %w[domain port active release_after_reference_cycles])
      identifier(reset['domain'], "#{path}.domain")
      identifier(reset['port'], "#{path}.port")
      enum(reset['active'], "#{path}.active", %w[low high])
      integer(reset['release_after_reference_cycles'], "#{path}.release_after_reference_cycles", minimum: 1)
      reset['domain']
    end
    unique(domains, 'reset domains')
    unique(values.map { |reset| reset['port'] }, 'reset ports')
    fail_contract('clock and reset domain sets differ') unless domains.sort == clock_domains.sort
  end

  def validate_external_ports(values)
    array(values, 'external_ports')
    names = values.map.with_index do |port, index|
      path = "external_ports[#{index}]"
      exact_hash(port, path, %w[name direction width], %w[owners required default_policy])
      identifier(port['name'], "#{path}.name")
      enum(port['direction'], "#{path}.direction", %w[input output])
      integer(port['width'], "#{path}.width", minimum: 1)
      boolean(port['required'], "#{path}.required") if port.key?('required')
      if port.key?('owners')
        array(port['owners'], "#{path}.owners")
        port['owners'].each { |owner| identifier(owner, "#{path}.owners") }
        unique(port['owners'], "#{path}.owners")
      end
      if port['direction'] == 'input' && port.fetch('required', false)
        enum(port['default_policy'], "#{path}.default_policy", DEFAULT_POLICIES)
      elsif port.key?('default_policy')
        enum(port['default_policy'], "#{path}.default_policy", DEFAULT_POLICIES)
      end
      port['name']
    end
    unique(names, 'external port names')
  end

  def validate_pin_connections(values, external_ports)
    array(values, 'pin_connections')
    ports = external_ports.to_h { |port| [port.fetch('name'), port] }
    destinations = values.map.with_index do |connection, index|
      path = "pin_connections[#{index}]"
      exact_hash(connection, path, %w[from to], %w[enable])
      connection.each do |key, name|
        identifier(name, "#{path}.#{key}")
        port = ports[name]
        direction = key == 'to' ? 'input' : 'output'
        fail_contract("#{path}.#{key} must name a declared #{direction}") unless port && port['direction'] == direction
      end
      width = ports.fetch(connection.fetch('to')).fetch('width')
      fail_contract("#{path} source and destination widths differ") unless
        ports.fetch(connection.fetch('from')).fetch('width') == width
      if connection.key?('enable')
        fail_contract("#{path}.enable width must be 1 or #{width}") unless
          [1, width].include?(ports.fetch(connection.fetch('enable')).fetch('width'))
      end
      connection.fetch('to')
    end
    unique(destinations, 'pin connection destinations')
  end

  def validate_memories(values, clock_domains)
    nonempty_array(values, 'memories')
    targets = values.map.with_index do |memory, index|
      path = "memories[#{index}]"
      exact_hash(memory, path,
                 %w[target role size clock_domain protocol address_width data_width id_width init provider_variant])
      identifier(memory['target'], "#{path}.target")
      enum(memory['role'], "#{path}.role", %w[boot data auxiliary])
      integer(memory['size'], "#{path}.size", minimum: 4)
      enum(memory['clock_domain'], "#{path}.clock_domain", clock_domains)
      enum(memory['protocol'], "#{path}.protocol", %w[axi4])
      integer(memory['address_width'], "#{path}.address_width", minimum: 1, maximum: 64)
      data_width = integer(memory['data_width'], "#{path}.data_width", minimum: 8, maximum: 1024)
      fail_contract("#{path}.data_width must be byte aligned") unless (data_width % 8).zero?
      integer(memory['id_width'], "#{path}.id_width", minimum: 1, maximum: 32)
      enum(memory['init'], "#{path}.init", %w[firmware zero])
      enum(memory['provider_variant'], "#{path}.provider_variant", %w[behavioral external])
      fail_contract("#{path} boot memory must use firmware init") if
        memory['role'] == 'boot' && memory['init'] != 'firmware'
      fail_contract("#{path} non-boot memory cannot use firmware init") if
        memory['role'] != 'boot' && memory['init'] == 'firmware'
      memory['target']
    end
    unique(targets, 'memory targets')
    boots = values.count { |memory| memory['role'] == 'boot' }
    fail_contract('simulation contract requires exactly one boot memory') unless boots == 1
    values.to_h { |memory| [memory['target'], memory] }
  end

  def validate_observers(value, memories, external_ports)
    exact_hash(value, 'observers', %w[console interrupts mailbox drain_targets])
    console = value['console']
    exact_hash(console, 'observers.console', %w[instance tx_port])
    identifier(console['instance'], 'observers.console.instance')
    identifier(console['tx_port'], 'observers.console.tx_port')
    tx = external_ports.find { |port| port['name'] == console['tx_port'] }
    fail_contract('console tx_port is not a declared output') unless tx && tx['direction'] == 'output'

    interrupts = value['interrupts']
    exact_hash(interrupts, 'observers.interrupts', %w[external software timer])
    interrupts.each do |role, interrupt|
      path = "observers.interrupts.#{role}"
      exact_hash(interrupt, path, %w[signal endpoint signal_kind sources])
      identifier(interrupt['signal'], "#{path}.signal")
      endpoint(interrupt['endpoint'], "#{path}.endpoint")
      enum(interrupt['signal_kind'], "#{path}.signal_kind", %w[level pulse])
      array(interrupt['sources'], "#{path}.sources")
      interrupt['sources'].each { |source| integer(source, "#{path}.sources", minimum: 1) }
      unique(interrupt['sources'], "#{path}.sources")
    end

    mailbox = value['mailbox']
    exact_hash(mailbox, 'observers.mailbox',
               %w[memory target offset stage_offset expected_offset got_offset pass_value fail_value])
    identifier(mailbox['memory'], 'observers.mailbox.memory')
    target = identifier(mailbox['target'], 'observers.mailbox.target')
    memory = memories[target]
    fail_contract("mailbox target #{target} is not a simulation memory") unless memory
    %w[offset stage_offset expected_offset got_offset].each do |name|
      offset = integer(mailbox[name], "observers.mailbox.#{name}", minimum: 0)
      fail_contract("observers.mailbox.#{name} must be 4-byte aligned") unless (offset % 4).zero?
      fail_contract("observers.mailbox.#{name} is outside #{target}") unless offset + 4 <= memory['size']
    end
    fail_contract('mailbox diagnostic offsets must be distinct') unless
      %w[offset stage_offset expected_offset got_offset].map { |name| mailbox[name] }.uniq.length == 4
    %w[pass_value fail_value].each do |name|
      integer(mailbox[name], "observers.mailbox.#{name}", minimum: 0, maximum: 0xffff_ffff)
    end
    fail_contract('mailbox PASS and FAIL values must differ') if mailbox['pass_value'] == mailbox['fail_value']

    drains = value['drain_targets']
    array(drains, 'observers.drain_targets')
    drains.each { |target_name| identifier(target_name, 'observers.drain_targets') }
    unique(drains, 'drain targets')
    fail_contract('drain targets must cover every simulation memory') unless drains.sort == memories.keys.sort
  end

  def validate_master_expectations(values)
    nonempty_array(values, 'master_expectations')
    names = []
    indices = []
    values.each_with_index do |expectation, array_index|
      path = "master_expectations[#{array_index}]"
      exact_hash(expectation, path,
                 %w[name index required min_accepted min_completed max_response_errors max_decerr])
      names << identifier(expectation['name'], "#{path}.name")
      indices << integer(expectation['index'], "#{path}.index", minimum: 0)
      boolean(expectation['required'], "#{path}.required")
      accepted = integer(expectation['min_accepted'], "#{path}.min_accepted", minimum: 0, maximum: 0xffff_ffff)
      completed = integer(expectation['min_completed'], "#{path}.min_completed", minimum: 0, maximum: 0xffff_ffff)
      integer(expectation['max_response_errors'], "#{path}.max_response_errors", minimum: 0, maximum: 0xffff_ffff)
      integer(expectation['max_decerr'], "#{path}.max_decerr", minimum: 0, maximum: 0xffff_ffff)
      fail_contract("#{path}.min_completed cannot exceed min_accepted") if completed > accepted
      fail_contract("#{path} required master must accept and complete at least one transaction") if
        expectation['required'] && (accepted.zero? || completed.zero?)
    end
    unique(names, 'master expectation names')
    unique(indices, 'master expectation indices')
    fail_contract('master expectation indices must be contiguous from zero') unless indices.sort == (0...indices.length).to_a
  end

  def validate_run(value, clock_domains)
    exact_hash(value, 'run', %w[
      mode error_response default_simulator seed timeout_cycles reference_clock_domain require_special_activity
    ])
    enum(value['mode'], 'run.mode', %w[firmware_boot external_axi])
    enum(value['error_response'], 'run.error_response',
         %w[precise_load_access_fault recoverable_bus_error fail_closed])
    if value['mode'] == 'external_axi' && value['error_response'] != 'recoverable_bus_error'
      fail_contract('external_axi run mode requires recoverable_bus_error capability')
    end
    enum(value['default_simulator'], 'run.default_simulator', %w[verilator xsim])
    integer(value['seed'], 'run.seed', minimum: 0, maximum: 0xffff_ffff)
    integer(value['timeout_cycles'], 'run.timeout_cycles', minimum: 1)
    enum(value['reference_clock_domain'], 'run.reference_clock_domain', clock_domains)
    boolean(value['require_special_activity'], 'run.require_special_activity')
  end

  def validate_result(value, mailbox)
    exact_hash(value, 'result', %w[pass_marker fail_marker pass_value fail_value])
    %w[pass_marker fail_marker].each { |name| identifier(value[name], "result.#{name}") }
    fail_contract('result PASS and FAIL markers must differ') if value['pass_marker'] == value['fail_marker']
    %w[pass_value fail_value].each do |name|
      integer(value[name], "result.#{name}", minimum: 0, maximum: 0xffff_ffff)
      fail_contract("result.#{name} differs from mailbox") unless value[name] == mailbox[name]
    end
  end

  def validate_ir(contract, ir)
    hash(ir, 'resolved IR')
    fail_contract('contract config differs from resolved IR') unless contract['config'] == ir['config']
    simulation = ir.dig('source_contract', 'project_resolution', 'simulation_contract')
    if simulation
      fail_contract('pin connections differ from resolved IR') unless
        contract.fetch('pin_connections', []) == simulation.fetch('pin_connections', [])
    end
    targets = ir.fetch('targets').to_h { |target| [target.fetch('name'), target] }
    masters = ir.fetch('masters').sort_by { |master| master.fetch('index') }
    expected_masters = contract.fetch('master_expectations').sort_by { |entry| entry.fetch('index') }
    fail_contract('master expectations differ from resolved IR') unless
      expected_masters.map { |entry| entry.fetch('name') } == masters.map { |master| master.fetch('name') }
    contract['memories'].each do |memory|
      target = targets[memory['target']]
      fail_contract("memory target #{memory['target']} is absent from resolved IR") unless target
      endpoint_contract = target.fetch('endpoint')
      %w[protocol data_width id_width clock_domain].each do |field|
        fail_contract("memory target #{memory['target']} #{field} differs from resolved IR") unless
          memory[field] == endpoint_contract[field]
      end
      address_width = endpoint_contract.fetch('address_width', ir.dig('fabric', 'address_width'))
      fail_contract("memory target #{memory['target']} address_width differs from resolved IR") unless
        memory['address_width'] == address_width
    end
    image_base = contract.dig('firmware', 'image_base')
    image_regions = ir.fetch('regions').select do |region|
      image_base >= region.fetch('start') && image_base < region.fetch('end')
    end
    fail_contract('firmware image base does not resolve to exactly one IR region') unless image_regions.length == 1
    fail_contract('firmware boot target differs from resolved IR') unless
      image_regions.first['target'] == contract.dig('firmware', 'boot_target')
  rescue KeyError => error
    fail_contract("resolved IR is missing #{error.key}")
  end

  def validate_output(contract, output_root, locked_outputs)
    fail_contract('output_root is required when locked_outputs are omitted') unless output_root || locked_outputs
    root = output_root && File.realpath(output_root)
    outputs = locked_outputs
    if outputs.nil?
      require 'yaml'
      lock_path = File.join(root, 'lock.yaml')
      fail_contract('generated output is missing lock.yaml') unless File.file?(lock_path)
      outputs = YAML.safe_load(File.read(lock_path), permitted_classes: [], aliases: false).fetch('outputs')
    end
    hash(outputs, 'locked outputs')
    paths = contract.dig('design', 'filelists').values + [contract.dig('firmware', 'build_contract')]
    paths += [
      "generated/#{contract['config']}_design_top.sv",
      contract.dig('design', 'simulation_file'),
      'generated/simulation_contract.yaml', 'resolved_ir.yaml'
    ]
    paths.uniq.each do |path|
      relative_path(path, 'referenced output path')
      fail_contract("referenced output #{path} is not covered by lock.yaml") unless outputs.key?(path)
      fail_contract("referenced output #{path} does not exist") if root && !File.file?(File.join(root, path))
    end
  rescue Errno::ENOENT => error
    fail_contract("cannot inspect generated output: #{error.message}")
  end

  def exact_hash(value, path, required, optional = [])
    hash(value, path)
    unknown = value.keys - required - optional
    missing = required - value.keys
    fail_contract("#{path} contains unknown field #{unknown.first}") unless unknown.empty?
    fail_contract("#{path} is missing #{missing.first}") unless missing.empty?
  end

  def hash(value, path)
    fail_contract("#{path} must be a map") unless value.is_a?(Hash) && value.keys.all? { |key| key.is_a?(String) }
    value
  end

  def array(value, path)
    fail_contract("#{path} must be an array") unless value.is_a?(Array)
    value
  end

  def nonempty_array(value, path)
    array(value, path)
    fail_contract("#{path} must not be empty") if value.empty?
    value
  end

  def integer(value, path, minimum:, maximum: nil)
    fail_contract("#{path} must be an integer") unless value.is_a?(Integer)
    fail_contract("#{path} must be at least #{minimum}") if value < minimum
    fail_contract("#{path} must be at most #{maximum}") if maximum && value > maximum
    value
  end

  def boolean(value, path)
    fail_contract("#{path} must be boolean") unless value == true || value == false
    value
  end

  def identifier(value, path)
    fail_contract("#{path} must be an identifier") unless value.is_a?(String) && value.match?(IDENTIFIER)
    value
  end

  def endpoint(value, path)
    fail_contract("#{path} must be instance.endpoint") unless
      value.is_a?(String) && value.match?(/\A[a-zA-Z_][a-zA-Z0-9_]*\.[a-zA-Z_][a-zA-Z0-9_]*\z/)
    value
  end

  def relative_path(value, path, suffix: nil)
    fail_contract("#{path} must be a relative path") unless value.is_a?(String) && value.match?(PATH)
    clean = Pathname.new(value).cleanpath.to_s
    fail_contract("#{path} escapes the generated output") if Pathname.new(value).absolute? || clean.start_with?('../')
    fail_contract("#{path} must end in #{suffix}") if suffix && !clean.end_with?(suffix)
    clean
  end

  def enum(value, path, values)
    fail_contract("#{path} must be one of #{values.join(',')}") unless values.include?(value)
    value
  end

  def unique(values, path)
    fail_contract("#{path} contain duplicates") unless values.uniq.length == values.length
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
