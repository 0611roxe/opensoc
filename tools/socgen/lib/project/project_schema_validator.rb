# frozen_string_literal: true

require_relative '../diagnostics'

# Strict schema and normalization for the small user-owned project format.
# The complete SocGen YAML remains an internal contract produced by the
# resolver; accepting unknown keys here would turn spelling mistakes into
# silently missing hardware.
module SocgenProjectSchemaValidator
  module_function

  PROJECT_SCHEMAS = [2].freeze
  TOP_KEYS = %w[
    schema name base_profile platform_profile identity system cpu clock_domains address_pools memories islands peripherals
    software simulation features preset_provenance
  ].freeze
  PRESET_PROVENANCE_KEYS = %w[schema name overlay_sha256 sources].freeze
  PRESET_SOURCE_KEYS = %w[path sha256].freeze
  IDENTITY_KEYS = %w[chip_id soc_version].freeze
  SYSTEM_KEYS = %w[
    fabric_data_width fabric_id_width address_width address_policy default_cdc_policy
  ].freeze
  POOL_KEYS = %w[start end alignment reserved].freeze
  RANGE_KEYS = %w[start end].freeze
  ISLAND_KEYS = %w[protocol clock_domain address_pool cdc].freeze
  PERIPHERAL_KEYS = %w[
    type enabled island address aliases irq access size clock_domain protocol parameters
    provider_variant clock_bindings reset_bindings connections
  ].freeze
  ALIAS_KEYS = %w[name address access].freeze
  CPU_KEYS = %w[type provider clock_domain reset_vector parameters].freeze
  CLOCK_DOMAIN_KEYS = %w[clock_port reset_port reset_active].freeze
  MEMORY_KEYS = %w[type role size address clock_domain provider_variant access read_only cacheable parameters].freeze
  SOFTWARE_KEYS = %w[
    profile workload xlen march mabi startup sources headers include_dirs image_base pass_mailbox
    stress_iterations stress_seed
  ].freeze
  SOFTWARE_PROFILES = %w[custom baremetal_selftest].freeze
  SOFTWARE_WORKLOADS = %w[register_only].freeze
  MAILBOX_KEYS = %w[memory offset value fail_value].freeze
  SIMULATION_KEYS = %w[
    timeout_cycles default_simulator seed clock_periods_ns clock_phases_ns reset_cycles master_expectations pin_connections
  ].freeze
  FEATURE_KEYS = %w[runtime_config].freeze
  RUNTIME_CONFIG_KEYS = %w[
    enabled base_address authorized_masters boot_regions timeout_cycles
  ].freeze
  MASTER_EXPECTATION_KEYS = %w[
    required min_accepted min_completed max_response_errors max_decerr
  ].freeze
  ADDRESS_POLICIES = %w[fixed auto preferred locked_auto].freeze
  CDC_POLICIES = %w[auto direct target_local].freeze
  PROTOCOLS = %w[axi4 ahb_lite apb3 apb4].freeze
  SIZE_SUFFIXES = {
    'KiB' => 1024,
    'MiB' => 1024 * 1024,
    'GiB' => 1024 * 1024 * 1024
  }.freeze

  def validate(project)
    project = hash(project, 'project')
    schema = integer(project['schema'], 'project.schema')
    error("project.schema must be one of #{PROJECT_SCHEMAS.join(', ')}") unless PROJECT_SCHEMAS.include?(schema)
    validate_project(project)
  end

  def validate_project(project)
    reject_unknown(project, TOP_KEYS, 'project')
    name = identifier(project['name'], 'project.name')
    base_profile = identifier(project['base_profile'], 'project.base_profile')
    platform_profile = identifier(project['platform_profile'], 'project.platform_profile')
    identity = validate_identity(project['identity'])
    system = validate_system(project.fetch('system', {}), keys: SYSTEM_KEYS)
    cpu = validate_cpu(project['cpu'], system.fetch('address_width'))
    clock_domains = validate_clock_domains(project['clock_domains'])
    pools = validate_pools(project.fetch('address_pools', {}), system.fetch('address_width'))
    islands = validate_islands(project.fetch('islands', {}), pools)
    memories = validate_memories(project['memories'])
    validate_memory_ranges(memories, system.fetch('address_width'))
    peripherals = validate_peripherals(project.fetch('peripherals', {}), islands)
    software = validate_software(project['software'], cpu, memories)
    simulation = validate_simulation(project.fetch('simulation', {}), clock_domains)
    features = validate_features(project.fetch('features', {}))
    preset_provenance = validate_preset_provenance(project['preset_provenance']) if
      project.key?('preset_provenance')
    validate_v2_domains(cpu, clock_domains, memories, islands, peripherals)
    validate_noncoherent_shared_memories(memories)
    error('project.peripherals must not be empty') if peripherals.empty?
    names = memories.keys + peripherals.keys
    error('project memory and peripheral names overlap') unless names.uniq.length == names.length
    result = {
      'schema' => 2, 'name' => name, 'base_profile' => base_profile,
      'platform_profile' => platform_profile,
      'identity' => identity,
      'system' => system, 'cpu' => cpu, 'clock_domains' => clock_domains,
      'address_pools' => pools, 'memories' => memories, 'islands' => islands,
      'peripherals' => peripherals, 'software' => software, 'simulation' => simulation,
      'features' => features
    }
    result['preset_provenance'] = preset_provenance if preset_provenance
    result
  end

  def validate_identity(value)
    value = hash(value, 'project.identity')
    reject_unknown(value, IDENTITY_KEYS, 'project.identity')
    IDENTITY_KEYS.to_h do |field|
      number = integer(value[field], "project.identity.#{field}")
      error("project.identity.#{field} must fit 32 bits") unless number.between?(0, 0xffff_ffff)
      [field, number]
    end
  end

  def validate_features(value)
    value = hash(value, 'project.features')
    reject_unknown(value, FEATURE_KEYS, 'project.features')
    runtime = hash(value.fetch('runtime_config', {}), 'project.features.runtime_config')
    reject_unknown(runtime, RUNTIME_CONFIG_KEYS, 'project.features.runtime_config')
    enabled = runtime.fetch('enabled', false)
    error('project.features.runtime_config.enabled must be boolean') unless [true, false].include?(enabled)
    return { 'runtime_config' => { 'enabled' => false } } unless enabled

    base = integer(runtime['base_address'], 'project.features.runtime_config.base_address')
    error('project.features.runtime_config.base_address must fit 32 bits') unless
      base.between?(0, 0xffff_ffff)
    masters = array(runtime.fetch('authorized_masters', ['core']),
                    'project.features.runtime_config.authorized_masters').map do |master|
      identifier(master, 'project.features.runtime_config.authorized_masters entry')
    end
    error('project.features.runtime_config.authorized_masters must not be empty') if masters.empty?
    error('project.features.runtime_config.authorized_masters has duplicates') unless masters.uniq == masters
    boot_regions = array(runtime.fetch('boot_regions', []),
                         'project.features.runtime_config.boot_regions').map do |region|
      identifier(region, 'project.features.runtime_config.boot_regions entry')
    end
    error('project.features.runtime_config.boot_regions has duplicates') unless
      boot_regions.uniq == boot_regions
    timeout = integer(runtime.fetch('timeout_cycles', 100_000),
                      'project.features.runtime_config.timeout_cycles')
    error('project.features.runtime_config.timeout_cycles must be 1..10000000') unless
      timeout.between?(1, 10_000_000)
    {
      'runtime_config' => {
        'enabled' => true, 'base_address' => base,
        'authorized_masters' => masters, 'boot_regions' => boot_regions,
        'timeout_cycles' => timeout
      }
    }
  end

  def validate_preset_provenance(value)
    value = hash(value, 'project.preset_provenance')
    reject_unknown(value, PRESET_PROVENANCE_KEYS, 'project.preset_provenance')
    error('project.preset_provenance.schema must be 1') unless value['schema'] == 1
    name = identifier(value['name'], 'project.preset_provenance.name')
    digest = sha256(value['overlay_sha256'], 'project.preset_provenance.overlay_sha256')
    sources = array(value['sources'], 'project.preset_provenance.sources').map.with_index do |entry, index|
      label = "project.preset_provenance.sources[#{index}]"
      entry = hash(entry, label)
      reject_unknown(entry, PRESET_SOURCE_KEYS, label)
      path = entry['path'].to_s
      error("#{label}.path must be repository-relative YAML") unless
        path.end_with?('.yaml') && !path.start_with?('/') && !path.split('/').include?('..')
      { 'path' => path, 'sha256' => sha256(entry['sha256'], "#{label}.sha256") }
    end
    error('project.preset_provenance.sources must not be empty') if sources.empty?
    error('project.preset_provenance.sources has duplicate paths') unless
      sources.map { |entry| entry['path'] }.uniq.length == sources.length
    { 'schema' => 1, 'name' => name, 'overlay_sha256' => digest, 'sources' => sources }
  end

  def sha256(value, label)
    text = value.to_s
    error("#{label} must be a lowercase SHA-256") unless text.match?(/\A[0-9a-f]{64}\z/)
    text
  end

  def validate_system(value, keys:)
    value = hash(value, 'project.system')
    reject_unknown(value, keys, 'project.system')
    data_width = integer(value.fetch('fabric_data_width', 64), 'project.system.fabric_data_width')
    error('project.system.fabric_data_width must be 32 or 64') unless [32, 64].include?(data_width)
    id_width = integer(value.fetch('fabric_id_width', 5), 'project.system.fabric_id_width')
    error('project.system.fabric_id_width must be 1..16') unless id_width.between?(1, 16)
    address_width = integer(value.fetch('address_width', 32), 'project.system.address_width')
    error('project.system.address_width must be 32 for the current typed-fabric providers') unless address_width == 32
    address_policy = value.fetch('address_policy', 'locked_auto').to_s
    error("unsupported address policy #{address_policy}") unless ADDRESS_POLICIES.include?(address_policy)
    cdc = value.fetch('default_cdc_policy', 'auto').to_s
    error("unsupported default CDC policy #{cdc}") unless CDC_POLICIES.include?(cdc)
    result = {
      'fabric_data_width' => data_width,
      'fabric_id_width' => id_width,
      'address_width' => address_width,
      'address_policy' => address_policy,
      'default_cdc_policy' => cdc
    }
    result
  end

  def validate_cpu(value, address_width)
    value = hash(value, 'project.cpu')
    reject_unknown(value, CPU_KEYS, 'project.cpu')
    type = identifier(value['type'], 'project.cpu.type')
    provider = identifier(value['provider'], 'project.cpu.provider')
    clock_domain = identifier(value.fetch('clock_domain', 'fabric'), 'project.cpu.clock_domain')
    reset_vector = integer(value['reset_vector'], 'project.cpu.reset_vector')
    error('project.cpu.reset_vector is outside the address width') unless
      reset_vector >= 0 && reset_vector < (1 << address_width)
    {
      'type' => type, 'provider' => provider, 'clock_domain' => clock_domain,
      'reset_vector' => reset_vector,
      'parameters' => scalar_parameters(value.fetch('parameters', {}), 'project.cpu.parameters')
    }
  end

  def validate_clock_domains(value)
    value = hash(value, 'project.clock_domains')
    error('project.clock_domains must not be empty') if value.empty?
    error('project.clock_domains supports at most eight static domains') if value.length > 8
    domains = value.keys.sort.to_h do |raw_name|
      name = identifier(raw_name, 'clock domain name')
      domain = hash(value.fetch(raw_name), "clock domain #{name}")
      reject_unknown(domain, CLOCK_DOMAIN_KEYS, "clock domain #{name}")
      active = domain.fetch('reset_active', 'low').to_s
      error("clock domain #{name}.reset_active must be low or high") unless %w[low high].include?(active)
      [name, {
        'clock_port' => identifier(domain['clock_port'], "clock domain #{name}.clock_port"),
        'reset_port' => identifier(domain['reset_port'], "clock domain #{name}.reset_port"),
        'reset_active' => active
      }]
    end
    ports = domains.values.flat_map { |domain| [domain.fetch('clock_port'), domain.fetch('reset_port')] }
    error('project.clock_domains has duplicate clock/reset ports') unless ports.uniq.length == ports.length
    error('project.clock_domains must define the fabric domain') unless domains.key?('fabric')
    domains
  end

  def validate_memories(value)
    value = hash(value, 'project.memories')
    error('project.memories must not be empty') if value.empty?
    memories = value.keys.sort.to_h do |raw_name|
      name = identifier(raw_name, 'memory name')
      memory = hash(value.fetch(raw_name), "memory #{name}")
      reject_unknown(memory, MEMORY_KEYS, "memory #{name}")
      type = identifier(memory.fetch('type', 'axi_sram'), "memory #{name}.type")
      role = memory.fetch('role', 'data').to_s
      error("memory #{name}.role must be boot or data") unless %w[boot data].include?(role)
      variant = memory.fetch('provider_variant', 'behavioral').to_s
      error("memory #{name}.provider_variant is unsupported") unless
        %w[behavioral external].include?(variant)
      read_only = memory.fetch('read_only', false)
      error("memory #{name}.read_only must be boolean") unless [true, false].include?(read_only)
      cacheable = memory.fetch('cacheable', true)
      error("memory #{name}.cacheable must be boolean") unless [true, false].include?(cacheable)
      access = array(memory.fetch('access', ['core']), "memory #{name}.access").map do |master|
        identifier(master, "memory #{name}.access entry")
      end
      error("memory #{name}.access must not be empty") if access.empty?
      error("memory #{name}.access has duplicates") unless access.uniq.length == access.length
      parameters = scalar_parameters(memory.fetch('parameters', {}), "memory #{name}.parameters")
      parameters['read_only'] = read_only unless parameters.key?('read_only')
      [name, {
        'type' => type, 'role' => role, 'size' => size(memory['size'], "memory #{name}.size"),
        'address' => address_request(memory.fetch('address', 'locked_auto'), "memory #{name}.address"),
        'clock_domain' => identifier(memory.fetch('clock_domain', 'fabric'), "memory #{name}.clock_domain"),
        'provider_variant' => variant, 'access' => access, 'cacheable' => cacheable,
        'parameters' => parameters
      }]
    end
    boots = memories.select { |_name, memory| memory.fetch('role') == 'boot' }
    error('project.memories requires exactly one boot memory') unless boots.length == 1
    memories
  end

  def validate_software(value, cpu, memories)
    value = hash(value, 'project.software')
    reject_unknown(value, SOFTWARE_KEYS, 'project.software')
    profile = value.fetch('profile', 'custom').to_s
    error("project.software.profile must be one of #{SOFTWARE_PROFILES.join(', ')}") unless
      SOFTWARE_PROFILES.include?(profile)
    xlen = integer(value['xlen'], 'project.software.xlen')
    error('project.software.xlen must be 32 or 64') unless [32, 64].include?(xlen)
    if profile == 'custom'
      error('project.software.workload is only valid for baremetal_selftest profile') if value.key?('workload')
      workload = 'custom'
    else
      workload = value.fetch('workload', 'register_only').to_s
      error("project.software.workload must be one of #{SOFTWARE_WORKLOADS.join(', ')}") unless
        SOFTWARE_WORKLOADS.include?(workload)
    end
    startup = relative_source(value['startup'], 'project.software.startup')
    sources = array(value.fetch('sources', []), 'project.software.sources').map.with_index do |source, index|
      relative_source(source, "project.software.sources[#{index}]")
    end
    error('project.software.sources must not be empty for custom profile') if
      profile == 'custom' && sources.empty?
    error('project.software.sources must be empty for baremetal_selftest profile') if
      profile == 'baremetal_selftest' && !sources.empty?
    headers, include_dirs = %w[headers include_dirs].map do |field|
      array(value.fetch(field, []), "project.software.#{field}").map.with_index do |path, index|
        relative_source(path, "project.software.#{field}[#{index}]")
      end.uniq
    end
    mailbox = validate_mailbox(value['pass_mailbox'], memories)
    stress_iterations = integer(value.fetch('stress_iterations', 0), 'project.software.stress_iterations')
    error('project.software.stress_iterations must be 0..1000000') unless
      stress_iterations.between?(0, 1_000_000)
    stress_seed = integer(value.fetch('stress_seed', 1), 'project.software.stress_seed')
    error('project.software.stress_seed must fit 32 bits') unless stress_seed.between?(0, 0xffff_ffff)
    image_base = integer(value.fetch('image_base', cpu.fetch('reset_vector')), 'project.software.image_base')
    boot = memories.find { |_name, memory| memory.fetch('role') == 'boot' }.last
    address = boot.fetch('address')
    error('boot memory address must be fixed in project schema 2') unless address.fetch('mode') == 'fixed'
    boot_start = address.fetch('value')
    boot_end = boot_start + boot.fetch('size')
    unless cpu.fetch('reset_vector').between?(boot_start, boot_end - 1) && image_base.between?(boot_start, boot_end - 1)
      error('CPU reset vector and software image base must be inside boot memory')
    end
    {
      'profile' => profile, 'workload' => workload,
      'xlen' => xlen,
      'march' => nonempty_string(value['march'], 'project.software.march'),
      'mabi' => nonempty_string(value['mabi'], 'project.software.mabi'),
      'startup' => startup, 'sources' => sources, 'headers' => headers,
      'include_dirs' => include_dirs, 'image_base' => image_base,
      'pass_mailbox' => mailbox, 'stress_iterations' => stress_iterations,
      'stress_seed' => stress_seed
    }
  end

  def validate_mailbox(value, memories)
    value = hash(value, 'project.software.pass_mailbox')
    reject_unknown(value, MAILBOX_KEYS, 'project.software.pass_mailbox')
    memory_name = identifier(value['memory'], 'project.software.pass_mailbox.memory')
    memory = memories[memory_name]
    error("project.software.pass_mailbox references unknown memory #{memory_name}") unless memory
    error('project.software.pass_mailbox memory must have role data') unless memory.fetch('role') == 'data'
    error('project.software.pass_mailbox memory must be writable') if memory.dig('parameters', 'read_only')
    offset = integer(value['offset'], 'project.software.pass_mailbox.offset')
    error('project.software.pass_mailbox offset must be 4-byte aligned and in range') unless
      offset >= 0 && (offset % 4).zero? && offset + 4 <= memory.fetch('size')
    pass_value = integer(value['value'], 'project.software.pass_mailbox.value')
    fail_value = integer(value.fetch('fail_value', 0xdeadc0de), 'project.software.pass_mailbox.fail_value')
    error('project.software.pass_mailbox values must fit 32 bits') unless
      [pass_value, fail_value].all? { |entry| entry.between?(0, 0xffff_ffff) }
    { 'memory' => memory_name, 'offset' => offset, 'value' => pass_value, 'fail_value' => fail_value }
  end

  def validate_simulation(value, clock_domains)
    value = hash(value, 'project.simulation')
    reject_unknown(value, SIMULATION_KEYS, 'project.simulation')
    timeout = integer(value.fetch('timeout_cycles', 200_000), 'project.simulation.timeout_cycles')
    error('project.simulation.timeout_cycles must be positive') unless timeout.positive?
    simulator = value.fetch('default_simulator', 'verilator').to_s
    error('project.simulation.default_simulator must be verilator or xsim') unless %w[verilator xsim].include?(simulator)
    seed = integer(value.fetch('seed', 1), 'project.simulation.seed')
    error('project.simulation.seed must fit 32 bits') unless seed.between?(0, 0xffff_ffff)
    ordered_domains = clock_domains.keys.sort_by { |name| [name == 'fabric' ? 0 : 1, name] }
    default_periods = ordered_domains.map.with_index do |name, index|
      [name, [10, 14, 22, 26, 34, 38, 46, 58].fetch(index, 58 + (index - 7) * 6)]
    end.to_h
    periods = simulation_domain_map(
      value.fetch('clock_periods_ns', default_periods), clock_domains,
      'project.simulation.clock_periods_ns', minimum: 2
    )
    periods.each do |domain, period|
      error("project.simulation.clock_periods_ns.#{domain} must be even") unless period.even?
    end
    phases = simulation_domain_map(
      value.fetch('clock_phases_ns', clock_domains.keys.to_h { |name| [name, 0] }), clock_domains,
      'project.simulation.clock_phases_ns', minimum: 0
    )
    phases.each do |domain, phase|
      error("project.simulation.clock_phases_ns.#{domain} must be less than its period") unless
        phase < periods.fetch(domain)
    end
    reset_cycles = integer(value.fetch('reset_cycles', 12), 'project.simulation.reset_cycles')
    error('project.simulation.reset_cycles must be positive') unless reset_cycles.positive?
    expectations = validate_master_expectations(value.fetch('master_expectations', {}))
    expectations['core'] ||= {
      'required' => true, 'min_accepted' => 1, 'min_completed' => 1,
      'max_response_errors' => 0, 'max_decerr' => 0
    }
    {
      'timeout_cycles' => timeout, 'default_simulator' => simulator, 'seed' => seed,
      'clock_periods_ns' => periods, 'clock_phases_ns' => phases, 'reset_cycles' => reset_cycles,
      'master_expectations' => expectations.sort.to_h,
      'pin_connections' => validate_pin_connections(value.fetch('pin_connections', []))
    }
  end

  def validate_pin_connections(value)
    error('project.simulation.pin_connections must be an array') unless value.is_a?(Array)
    connections = value.map.with_index do |connection, index|
      path = "project.simulation.pin_connections[#{index}]"
      connection = hash(connection, path)
      reject_unknown(connection, %w[from to enable], path)
      %w[from to].each { |key| error("#{path} missing #{key}") unless connection.key?(key) }
      connection.to_h { |key, port| [key, identifier(port, "#{path}.#{key}")] }
    end
    destinations = connections.map { |connection| connection.fetch('to') }
    error('project.simulation.pin_connections has duplicate destinations') unless destinations.uniq == destinations
    connections
  end

  def validate_master_expectations(value)
    value = hash(value, 'project.simulation.master_expectations')
    value.to_h do |name, expectation|
      master = identifier(name, 'project.simulation.master_expectations master')
      path = "project.simulation.master_expectations.#{master}"
      expectation = hash(expectation, path)
      reject_unknown(expectation, MASTER_EXPECTATION_KEYS, path)
      required = boolean(expectation.fetch('required', false), "#{path}.required")
      accepted = integer(expectation.fetch('min_accepted', required ? 1 : 0), "#{path}.min_accepted")
      completed = integer(expectation.fetch('min_completed', accepted), "#{path}.min_completed")
      response_errors = integer(expectation.fetch('max_response_errors', 0), "#{path}.max_response_errors")
      decerr = integer(expectation.fetch('max_decerr', 0), "#{path}.max_decerr")
      error("#{path} minima must fit 32 bits") unless
        [accepted, completed, response_errors, decerr].all? { |entry| entry.between?(0, 0xffff_ffff) }
      error("#{path}.min_completed cannot exceed min_accepted") if completed > accepted
      error("#{path} required master must accept and complete at least one transaction") if
        required && (accepted.zero? || completed.zero?)
      [master, { 'required' => required, 'min_accepted' => accepted, 'min_completed' => completed,
                 'max_response_errors' => response_errors, 'max_decerr' => decerr }]
    end
  end

  def simulation_domain_map(value, clock_domains, label, minimum:)
    value = hash(value, label)
    unknown = value.keys.map(&:to_s) - clock_domains.keys
    error("#{label} references unknown clock domain #{unknown.first}") unless unknown.empty?
    missing = clock_domains.keys - value.keys.map(&:to_s)
    error("#{label} is missing clock domain #{missing.first}") unless missing.empty?
    clock_domains.keys.sort.to_h do |domain|
      raw = value.key?(domain) ? value.fetch(domain) : value.fetch(domain.to_sym)
      number = integer(raw, "#{label}.#{domain}")
      error("#{label}.#{domain} must be at least #{minimum}") unless number >= minimum
      [domain, number]
    end
  end

  def validate_v2_domains(cpu, clock_domains, memories, islands, peripherals)
    references = [["CPU #{cpu['type']}", cpu.fetch('clock_domain')]]
    memories.each { |name, memory| references << ["memory #{name}", memory.fetch('clock_domain')] }
    islands.each { |name, island| references << ["island #{name}", island.fetch('clock_domain')] }
    peripherals.each do |name, peripheral|
      references << ["peripheral #{name}", peripheral.fetch('clock_domain')] if peripheral.key?('clock_domain')
    end
    references.each do |owner, domain|
      error("#{owner} references unknown clock domain #{domain}") unless clock_domains.key?(domain)
    end
  end

  def validate_noncoherent_shared_memories(memories)
    memories.each do |name, memory|
      non_cpu_masters = memory.fetch('access').reject { |master| master == 'core' }
      next if non_cpu_masters.empty? || memory.fetch('cacheable') == false

      error("memory #{name} is cacheable but shared with non-coherent masters: " \
            "#{non_cpu_masters.sort.join(',')}")
    end
  end

  def validate_memory_ranges(memories, address_width)
    limit = 1 << address_width
    memories.each do |name, memory|
      address = memory.fetch('address')
      next unless address.key?('value')

      start_address = address.fetch('value')
      end_address = start_address + memory.fetch('size')
      error("memory #{name} exceeds #{address_width}-bit address space") unless
        start_address >= 0 && start_address < limit && end_address > start_address && end_address <= limit
    end
  end

  def validate_pools(value, address_width)
    value = hash(value, 'project.address_pools')
    limit = 1 << address_width
    value.keys.sort.to_h do |raw_name|
      name = identifier(raw_name, 'address pool name')
      pool = hash(value.fetch(raw_name), "address pool #{name}")
      reject_unknown(pool, POOL_KEYS, "address pool #{name}")
      start_address = integer(pool['start'], "address pool #{name}.start")
      end_address = integer(pool['end'], "address pool #{name}.end")
      alignment = size(pool.fetch('alignment', 1), "address pool #{name}.alignment")
      error("address pool #{name} has invalid range") unless
        start_address >= 0 && start_address < end_address && end_address <= limit
      error("address pool #{name}.alignment must be a power of two") unless power_of_two?(alignment)
      reserved = array(pool.fetch('reserved', []), "address pool #{name}.reserved").map.with_index do |entry, index|
        entry = hash(entry, "address pool #{name}.reserved[#{index}]")
        reject_unknown(entry, RANGE_KEYS, "address pool #{name}.reserved[#{index}]")
        range_start = integer(entry['start'], "address pool #{name}.reserved[#{index}].start")
        range_end = integer(entry['end'], "address pool #{name}.reserved[#{index}].end")
        error("address pool #{name}.reserved[#{index}] has invalid range") unless
          range_start >= start_address && range_start < range_end && range_end <= end_address
        { 'start' => range_start, 'end' => range_end }
      end
      [name, { 'start' => start_address, 'end' => end_address,
               'alignment' => alignment, 'reserved' => reserved }]
    end
  end

  def validate_islands(value, pools)
    value = hash(value, 'project.islands')
    value.keys.sort.to_h do |raw_name|
      name = identifier(raw_name, 'island name')
      island = hash(value.fetch(raw_name), "island #{name}")
      reject_unknown(island, ISLAND_KEYS, "island #{name}")
      protocol = island.fetch('protocol', 'apb4').to_s
      error("island #{name}.protocol must be apb3 or apb4") unless %w[apb3 apb4].include?(protocol)
      clock_domain = identifier(island.fetch('clock_domain', 'apb'), "island #{name}.clock_domain")
      address_pool = identifier(island.fetch('address_pool', 'peripheral'), "island #{name}.address_pool")
      error("island #{name} references unknown address pool #{address_pool}") if
        !pools.empty? && !pools.key?(address_pool)
      cdc = island.fetch('cdc', 'auto').to_s
      error("island #{name}.cdc is unsupported") unless CDC_POLICIES.include?(cdc)
      [name, { 'protocol' => protocol, 'clock_domain' => clock_domain,
               'address_pool' => address_pool, 'cdc' => cdc }]
    end
  end

  def validate_peripherals(value, islands)
    value = hash(value, 'project.peripherals')
    value.keys.sort.to_h do |raw_name|
      name = identifier(raw_name, 'peripheral name')
      peripheral = hash(value.fetch(raw_name), "peripheral #{name}")
      reject_unknown(peripheral, PERIPHERAL_KEYS, "peripheral #{name}")
      type = identifier(peripheral['type'], "peripheral #{name}.type")
      enabled = peripheral.fetch('enabled', true)
      error("peripheral #{name}.enabled must be boolean") unless [true, false].include?(enabled)
      island = peripheral['island'] && identifier(peripheral['island'], "peripheral #{name}.island")
      error("peripheral #{name} references unknown island #{island}") if
        island && !islands.empty? && !islands.key?(island)
      address = address_request(peripheral.fetch('address', 'auto'), "peripheral #{name}.address")
      irq = irq_request(peripheral.fetch('irq', 'auto'), "peripheral #{name}.irq")
      access = array(peripheral.fetch('access', ['core']), "peripheral #{name}.access").map do |master|
        identifier(master, "peripheral #{name}.access entry")
      end
      error("peripheral #{name}.access must not be empty") if access.empty?
      error("peripheral #{name}.access has duplicates") unless access.uniq.length == access.length
      result = {
        'type' => type, 'enabled' => enabled, 'address' => address,
        'irq' => irq, 'access' => access
      }
      aliases = validate_aliases(peripheral.fetch('aliases', []), name, access)
      result['aliases'] = aliases unless aliases.empty?
      result['island'] = island if island
      result['size'] = size(peripheral['size'], "peripheral #{name}.size") if peripheral.key?('size')
      if peripheral.key?('clock_domain')
        result['clock_domain'] = identifier(peripheral['clock_domain'], "peripheral #{name}.clock_domain")
      end
      if peripheral.key?('protocol')
        protocol = peripheral['protocol'].to_s
        error("peripheral #{name}.protocol is unsupported") unless PROTOCOLS.include?(protocol)
        result['protocol'] = protocol
      end
      result['provider_variant'] = identifier(
        peripheral['provider_variant'], "peripheral #{name}.provider_variant"
      ) if peripheral.key?('provider_variant')
      result['parameters'] = scalar_parameters(peripheral.fetch('parameters', {}), "peripheral #{name}.parameters")
      clock_bindings = role_bindings(peripheral.fetch('clock_bindings', {}), "peripheral #{name}.clock_bindings")
      reset_bindings = role_bindings(peripheral.fetch('reset_bindings', {}), "peripheral #{name}.reset_bindings")
      connections = connection_bindings(peripheral.fetch('connections', {}), "peripheral #{name}.connections")
      result['clock_bindings'] = clock_bindings unless clock_bindings.empty?
      result['reset_bindings'] = reset_bindings unless reset_bindings.empty?
      result['connections'] = connections unless connections.empty?
      [name, result]
    end
  end

  def validate_aliases(value, peripheral_name, default_access)
    aliases = array(value, "peripheral #{peripheral_name}.aliases").map.with_index do |raw, index|
      label = "peripheral #{peripheral_name}.aliases[#{index}]"
      entry = hash(raw, label)
      reject_unknown(entry, ALIAS_KEYS, label)
      error("#{label} is missing name") unless entry.key?('name')
      error("#{label} is missing address") unless entry.key?('address')
      name = identifier(entry['name'], "#{label}.name")
      error("#{label}.name must differ from its peripheral") if name == peripheral_name
      access = array(entry.fetch('access', default_access), "#{label}.access").map do |master|
        identifier(master, "#{label}.access entry")
      end
      error("#{label}.access must not be empty") if access.empty?
      error("#{label}.access has duplicates") unless access.uniq.length == access.length
      { 'name' => name, 'address' => address_request(entry['address'], "#{label}.address"),
        'access' => access }
    end
    names = aliases.map { |entry| entry.fetch('name') }
    error("peripheral #{peripheral_name}.aliases has duplicate names") unless names.uniq.length == names.length
    aliases
  end

  def address_request(value, label)
    return { 'mode' => 'fixed', 'value' => value } if value.is_a?(Integer) && value >= 0
    text = value.to_s
    return { 'mode' => text } if %w[auto locked_auto].include?(text)
    match = text.match(/\A(fixed|preferred):(0[xX][0-9a-fA-F]+|[0-9]+)\z/)
    error("#{label} must be auto, locked_auto, fixed:ADDRESS or preferred:ADDRESS") unless match
    { 'mode' => match[1], 'value' => integer(match[2], label) }
  end

  def irq_request(value, label)
    return { 'mode' => 'fixed', 'value' => value } if value.is_a?(Integer) && value.positive?
    text = value.to_s
    return { 'mode' => text } if %w[auto none].include?(text)
    match = text.match(/\Afixed:([1-9][0-9]*|0[xX][0-9a-fA-F]+)\z/)
    error("#{label} must be auto, none or fixed:SOURCE") unless match
    source = integer(match[1], label)
    error("#{label} source must be positive") unless source.positive?
    { 'mode' => 'fixed', 'value' => source }
  end

  def scalar_parameters(value, label)
    value = hash(value, label)
    value.keys.sort.to_h do |key|
      name = identifier(key, "#{label} key")
      entry = value.fetch(key)
      error("#{label}.#{name} must be scalar") unless
        entry.is_a?(String) || entry.is_a?(Integer) || entry == true || entry == false
      [name, entry]
    end
  end

  def role_bindings(value, label)
    value = hash(value, label)
    value.keys.sort.to_h do |key|
      role = identifier(key, "#{label} role")
      [role, identifier(value.fetch(key), "#{label}.#{role}")]
    end
  end

  def connection_bindings(value, label)
    value = hash(value, label)
    value.keys.sort.to_h do |key|
      endpoint = identifier(key, "#{label} endpoint")
      peer = value.fetch(key).to_s
      error("#{label}.#{endpoint} must be INSTANCE.ENDPOINT") unless
        peer.match?(/\A[a-zA-Z][a-zA-Z0-9_]*\.[a-zA-Z][a-zA-Z0-9_]*\z/)
      [endpoint, peer]
    end
  end

  def relative_source(value, label)
    source = nonempty_string(value, label)
    components = source.split('/')
    error("#{label} must be a repository-relative path") if source.start_with?('/') || components.include?('..')
    source
  end

  def nonempty_string(value, label)
    error("#{label} must be a non-empty string") unless value.is_a?(String) && !value.empty?
    value
  end

  def size(value, label)
    return value if value.is_a?(Integer) && value.positive?
    match = value.to_s.match(/\A([1-9][0-9]*)(KiB|MiB|GiB)\z/)
    return match[1].to_i * SIZE_SUFFIXES.fetch(match[2]) if match
    parsed = integer(value, label)
    error("#{label} must be positive") unless parsed.positive?
    parsed
  end

  def reject_unknown(value, allowed, label)
    unknown = value.keys.map(&:to_s) - allowed
    error("#{label} has unknown fields: #{unknown.sort.join(', ')}") unless unknown.empty?
  end

  def identifier(value, label)
    name = value.to_s
    error("#{label} must be an identifier") unless name.match?(/\A[a-zA-Z][a-zA-Z0-9_]*\z/)
    name
  end

  def integer(value, label)
    return value if value.is_a?(Integer)
    Integer(value.to_s, 0)
  rescue ArgumentError, TypeError
    error("#{label} must be an integer")
  end

  def boolean(value, label)
    error("#{label} must be boolean") unless [true, false].include?(value)
    value
  end

  def hash(value, label)
    error("#{label} must be a map") unless value.is_a?(Hash)
    value
  end

  def array(value, label)
    error("#{label} must be an array") unless value.is_a?(Array)
    value
  end

  def power_of_two?(value)
    value.positive? && (value & (value - 1)).zero?
  end

  def error(message)
    raise SocgenDiagnostics::Error.new(message, code: 'SOCGEN-E423', context: 'project schema')
  end
end
