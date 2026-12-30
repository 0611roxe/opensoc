# frozen_string_literal: true

require 'digest'
require 'pathname'
require 'yaml'
require_relative 'address_allocator'
require_relative '../catalog/catalog_loader'
require_relative '../catalog/catalog_implementation'
require_relative '../compiler/config_loader'
require_relative '../catalog/core_catalog_loader'
require_relative '../diagnostics'
require_relative '../contracts/fragment_contract'
require_relative 'interrupt_allocator'
require_relative 'project_model'
require_relative 'project_resolution'
require_relative 'project_schema_validator'
require_relative 'platform_profile_loader'
require_relative 'platform_profile_validator'
require_relative '../catalog/capabilities'
require_relative 'core_resolution'
require_relative '../catalog/software_provider_registry'
require_relative '../catalog/source_bundle_loader'
require_relative 'system_identity'
require_relative '../artifacts/software_dependencies'

# Resolves registered project resources into the common compiler model.
module SocgenProjectResolver
  ALLOCATION_SCHEMA = 1
  SUPPORTED_BASES = {
    'project_base' => 'soc/configs/project_base.yaml'
  }.freeze
  module_function

  def resolve(project_path:, root:, previous_lock_path: nil)
    root = File.realpath(root)
    project_real = inside_file(project_path, root, 'project')
    raw_project = load_yaml(project_real, 'project')
    input_project = SocgenProjectSchemaValidator.validate(raw_project)
    canonical_project = input_project
    platform_root = File.join(root, 'soc', 'platform_profiles')
    platform_profile = SocgenPlatformProfileLoader.load(
      platform_root, canonical_project.fetch('platform_profile')
    )
    project = SocgenProjectModel.resolver_view(canonical_project)
    base_relative = SUPPORTED_BASES[project.fetch('base_profile')]
    error("unsupported base profile #{project.fetch('base_profile')}", code: 'SOCGEN-E423') unless base_relative
    base_path = File.join(root, base_relative)
    base, base_sources = SocgenConfigLoader.load(base_path, root: root)
    validate_boot_contract!(base)
    catalog_root = File.join(root, 'soc', 'catalog')
    catalog = SocgenCatalogLoader.load(catalog_root)
    entries = catalog.fetch('entries')
    validate_memory_catalog!(canonical_project, entries)
    source_bundles = SocgenSourceBundleLoader.load(
      File.join(root, 'soc', 'source_bundles.yaml'), root: root
    )
    SocgenSourceBundleLoader.validate_catalog!(entries, source_bundles)
    SocgenSoftwareProviderRegistry.validate_catalog!(entries)
    core_catalog = SocgenCoreCatalogLoader.load(catalog_root)
    previous_lock = previous_lock_path && File.file?(previous_lock_path) ?
      load_allocation_lock(previous_lock_path) : empty_lock

    validate_instance_contracts(
      project, entries, source_bundles: source_bundles,
      platform_profile: platform_profile,
      declared_domains: canonical_project.fetch('clock_domains').keys,
      strict_domains: true
    )
    enabled = project.fetch('peripherals').select { |_name, instance| instance.fetch('enabled') }
    managed_names = project.fetch('peripherals').keys
    masters = deep_copy(base.fetch('masters'))
    enabled.keys.sort.each do |name|
      initiator = entries.fetch(enabled.fetch(name).fetch('type'))['initiator']
      next unless initiator
      masters << {
        'name' => "#{name}#{initiator.fetch('name_suffix')}",
        'protocol' => initiator.fetch('protocol'), 'data_width' => initiator.fetch('data_width'),
        'id_width' => initiator.fetch('id_width'), 'clock_domain' => initiator.fetch('clock_domain'),
        'security' => initiator.fetch('security')
      }
    end
    system = project.fetch('system')
    core_contract = resolve_core_contract(canonical_project, system, core_catalog)
    if core_contract
      core_master = masters.find { |master| master.fetch('name') == 'core' }
      error('selected base has no core master', code: 'SOCGEN-E423') unless core_master
      core_master['data_width'] = system.fetch('fabric_data_width')
      core_master['id_width'] = system.fetch('fabric_id_width')
      core_master['clock_domain'] = canonical_project.dig('cpu', 'clock_domain') || core_master.fetch('clock_domain')
    end
    masters = assign_array_indices(masters, previous_lock.dig('indices', 'masters'))
    master_names = masters.map { |master| master.fetch('name').to_s }
    validate_access(enabled, master_names)
    config = deep_copy(base)
    config.delete('base_config')
    config.delete('reference_map')
    config.delete('bridges')
    config.delete('paths')
    # The project model and the flattened fabric description use separate
    # data formats; both enter the same compiler stages.
    config['schema'] = 2
    config['name'] = project.fetch('name')
    config['backend'] = 'typed_fabric'
    config['path_planning'] = 'capability'
    config['adapter_catalog'] ||= 'soc/ip/adapters/ocn_adapter_catalog.yaml'
    # Project generation always keeps the runtime/simulation closure as the
    # active provider mode. A separately audited synthesis-analysis closure is
    # emitted when the selected Core advertises that capability.
    config['provider_modes'] = ['simulation']
    provider_manifests = provider_manifests_for(enabled, entries, source_bundles)
    provider_manifests.concat(
      memory_provider_manifests_for(canonical_project, entries, source_bundles)
    )
    provider_manifests.concat(core_contract.fetch('manifests')) if core_contract
    provider_manifests.uniq!
    config['ip_manifests'].concat(provider_manifests)
    config['platform'] = nil
    config['features'] = deep_copy(
      canonical_project.fetch('features', config.fetch('features', {}))
    )
    config['software'] = deep_copy(config.fetch('software'))
    config['software']['image_base'] = canonical_project.dig('software', 'image_base')
    config['fabric'] = deep_copy(config.fetch('fabric'))
    config['fabric']['data_width'] = system.fetch('fabric_data_width')
    config['fabric']['address_width'] = system.fetch('address_width')
    config['fabric']['local_id_width'] = system.fetch('fabric_id_width')
    config['fabric']['target_id_width'] = system.fetch('fabric_id_width') + bit_width(masters.length - 1)
    config['clock_domains'] = canonical_project.fetch('clock_domains').to_h do |name, domain|
      [name, {
        'clock' => domain.fetch('clock_port'), 'reset' => domain.fetch('reset_port'),
        'source' => 'external', 'reset_active' => domain.fetch('reset_active')
      }]
    end
    config['masters'] = masters
    apply_core!(config, core_contract.fetch('provider')) if core_contract && !core_contract.fetch('manifests').empty?

    base_regions = deep_copy(base.fetch('regions')).reject { |region| managed_names.include?(region.fetch('name')) }
    base_peripherals = deep_copy(base.fetch('peripherals', [])).reject do |peripheral|
      managed_names.include?(peripheral.fetch('name'))
    end
    base_interrupts = deep_copy(base.fetch('interrupts', [])).reject do |interrupt|
      managed_names.include?(interrupt.fetch('owner', '')) || managed_names.include?(interrupt.fetch('name', ''))
    end
    base_targets = deep_copy(base.fetch('targets'))
    _boot_name, boot = canonical_project.fetch('memories').find do |_name, memory|
      memory.fetch('role') == 'boot'
    end
    boot_start = boot.dig('address', 'value')
    boot_end = boot_start + boot.fetch('size')
    boot_region = base_regions.find { |region| region.dig('attributes', 'executable') }
    error('schema-2 boot memory target is absent from the project base', code: 'SOCGEN-E426') unless boot_region
    boot_region['start'] = boot_start
    boot_region['end'] = boot_end
    boot_region['access'] = boot.fetch('access')
    boot_region['attributes']['cacheable'] = boot.fetch('cacheable')
    boot_target = base_targets.fetch(boot_region.fetch('target'))
    boot_target['data_width'] = system.fetch('fabric_data_width')
    boot_target['id_width'] = config.dig('fabric', 'target_id_width')
    boot_target['clock_domain'] = boot.fetch('clock_domain')
    base_islands = deep_copy(base.fetch('islands', {}))

    address_result = allocate_addresses(
      project, enabled, entries, base_regions, previous_lock.fetch('address'), system.fetch('address_width')
    )
    interrupt_result = allocate_interrupts(
      enabled, entries, base_interrupts, previous_lock.fetch('interrupt'), project
    )

    generated_regions = []
    generated_peripherals = []
    generated_interrupts = []
    target_specs = {}
    island_members = Hash.new { |hash, key| hash[key] = [] }

    enabled.keys.sort.each do |name|
      instance = enabled.fetch(name)
      entry = entries.fetch(instance.fetch('type'))
      allocation = address_result.fetch('allocations').fetch(name)
      aliases = instance.fetch('aliases', []).map do |alias_entry|
        alias_allocation = address_result.fetch('allocations').fetch(alias_entry.fetch('name'))
        {
          'name' => alias_entry.fetch('name'), 'start' => alias_allocation.fetch('base'),
          'end' => alias_allocation.fetch('end'), 'access' => alias_entry.fetch('access')
        }
      end
      protocol = instance.fetch('protocol', entry.dig('interface', 'default_protocol'))
      clock_domain = resolved_clock_domain(instance, entry, project)
      if instance['island']
        island_name = instance.fetch('island')
        island = resolved_island(island_name, project, base_islands)
        target_specs[island_name] = island_target(island_name, island)
        target_name = island_name
        island_members[island_name] << name
        generated_peripherals << {
          'name' => name, 'island' => island_name,
          'start' => allocation.fetch('base'), 'end' => allocation.fetch('end'),
          'aliases' => aliases, 'irq' => 0
        }
      else
        target_name = name
        target_specs[name] = SocgenResolution::CatalogCapabilities.direct_target(
          entry: entry, protocol: protocol, clock_domain: clock_domain,
          fabric_data_width: config.fetch('fabric').fetch('data_width'),
          target_id_width: config.fetch('fabric').fetch('target_id_width')
        )
      end
      generated_regions << {
        'name' => name, 'target' => target_name,
        'start' => allocation.fetch('base'), 'end' => allocation.fetch('end'),
        'access' => instance.fetch('access'),
        'attributes' => region_attributes(entry, instance)
      }
      aliases.each do |alias_entry|
        generated_regions << {
          'name' => alias_entry.fetch('name'), 'target' => target_name,
          'start' => alias_entry.fetch('start'), 'end' => alias_entry.fetch('end'),
          'access' => alias_entry.fetch('access'),
          'attributes' => region_attributes(entry, instance)
                            .merge('alias_of' => name)
        }
      end
      if entry.dig('interrupts', 'role') == 'plic_source'
        entry.fetch('interrupts').fetch('count').times do |irq_index|
          key = irq_index.zero? ? name : "#{name}:#{irq_index}"
          irq = interrupt_result.fetch('allocations').fetch(key)
          generated_interrupts << {
            'name' => key.tr(':', '_'), 'source' => irq.fetch('source'), 'owner' => name,
            'clock_domain' => clock_domain, 'plic_target' => 'machine_external',
            'sync_chain' => %w[source_sync plic_gateway target_sync]
          }
        end
      end
    end

    # Remove an explicitly disabled direct target or now-empty managed island.
    managed_names.each { |name| base_targets.delete(name) }
    project.fetch('islands').each_key { |name| base_targets.delete(name) if island_members[name].empty? }
    target_specs.each { |name, spec| base_targets[name] = spec }
    config['targets'] = assign_indices(base_targets, previous_lock.dig('indices', 'targets'))

    regions = base_regions + generated_regions
    config['regions'] = assign_array_indices(regions, previous_lock.dig('indices', 'regions'))

    project_island_names = project.fetch('islands').keys
    project_island_names.each { |name| base_islands.delete(name) }
    island_members.each do |name, names|
      island = resolved_island(name, project, base_islands)
      ordered_names = stable_local_order(name, names, previous_lock.dig('indices', 'island_peripherals', name))
      windows = generated_regions.select { |region| region.fetch('target') == name }
                                 .sort_by { |region| region.fetch('start') }
                                 .map { |region| region.slice('start', 'end') }
      base_islands[name] = {
        'protocol' => island.fetch('protocol'), 'target' => name,
        'clock_domain' => island.fetch('clock_domain'),
        'peripherals' => ordered_names, 'windows' => windows
      }
    end
    config['islands'] = base_islands
    config['peripherals'] = base_peripherals + generated_peripherals
    config['interrupts'] = base_interrupts + generated_interrupts
    config['configuration_inputs'] = configuration_inputs(
      root, project_real, base_sources, catalog_root, platform_profile, source_bundles
    )
    software_contract = deep_copy(canonical_project.fetch('software'))
    software_contract['generated_headers'] = SocgenSoftwareDependencies.generated_headers(canonical_project.fetch('name'))
    software_inputs = software_source_inputs(root, canonical_project)
    if software_contract.fetch('profile') == 'baremetal_selftest'
      software_inputs.concat(software_provider_inputs(root, enabled, entries, selftest: true))
      software_contract['include_dirs'] = (software_contract.fetch('include_dirs') + ['software/socgen/include']).uniq
    end
    software_inputs = SocgenSoftwareDependencies.collect(
      root: root, sources: software_inputs, headers: software_contract.fetch('headers'),
      include_dirs: software_contract.fetch('include_dirs'), generated_headers: software_contract.fetch('generated_headers')
    )
    software_contract['headers'] = (software_inputs - [
      software_contract.fetch('startup'), *software_contract.fetch('sources')
    ]).sort
    config['configuration_inputs'].concat(software_inputs)
    config['configuration_inputs'].concat(provider_manifests)
    config['configuration_inputs'].uniq!
    config['configuration_inputs'].sort!


    resolved_provider_instances = provider_instances(
      enabled, entries, source_bundles, config, address_result, generated_interrupts
    )
    resolved_system_roles = resolve_system_roles(enabled, entries, platform_profile: platform_profile)
    resolved_system_identity = SocgenSystemIdentity.build(
      project: canonical_project, model: config,
      provider_instances: resolved_provider_instances, system_roles: resolved_system_roles
    )
    identity_instance = resolved_provider_instances.find do |instance|
      instance.fetch('name') == resolved_system_identity.fetch('instance')
    end
    error('resolved system_identity provider instance is missing', code: 'SOCGEN-E429') unless identity_instance
    identity_instance['parameters'] = identity_instance.fetch('parameters').merge(
      SocgenSystemIdentity.parameters(resolved_system_identity)
    )

    candidate_lock = allocation_lock(
      root: root, project_path: project_real, project: canonical_project, catalog: catalog,
      platform_profile: platform_profile, source_bundles: source_bundles,
      base_sources: base_sources, address_result: address_result,
      interrupt_result: interrupt_result, config: config,
      provider_instances: resolved_provider_instances, master_instance: core_contract,
      system_roles: resolved_system_roles, system_identity: resolved_system_identity
    )
    config['project_resolution'] = {
      'schema' => 1, 'project' => relative(root, project_real),
      'project_schema' => canonical_project.fetch('schema'),
      'input_project_schema' => input_project.fetch('schema'),
      'base_profile' => project.fetch('base_profile'),
      'platform_profile' => platform_profile.fetch('name'),
      'platform_profile_schema' => platform_profile.fetch('schema'),
      'platform_profile_version' => platform_profile.fetch('version'),
      'platform_profile_sha256' => sha256(platform_profile.fetch('source')),
      'source_bundle_schema' => source_bundles.fetch('schema'),
      'source_bundle_sha256' => sha256(source_bundles.fetch('source')),
      'address_policy' => system.fetch('address_policy'),
      'allocation_schema' => ALLOCATION_SCHEMA,
      'catalog_schema' => catalog.fetch('schema'),
      'catalog_version' => catalog.fetch('catalog_version'),
      'fragment_abi' => SocgenFragmentContract::ABI,
      'allocation_sha256' => digest(candidate_lock),
      'provider_profile' => system.fetch('provider_profile'),
      'provider_backend' => system.fetch('provider_backend'),
      'provider_composition' => SocgenResolution::CatalogCapabilities.provider_composition(enabled, entries),
      'master_instance' => core_contract && deep_copy(core_contract),
      'implementation_status' => provider_manifests.empty? ?
        'catalog_structural_provider' : 'catalog_real_provider_bound',
      'instances' => resolved_provider_instances,
      'system_roles' => resolved_system_roles,
      'system_identity' => deep_copy(resolved_system_identity),
      'reset_policy' => {
        'kind' => 'static_global',
        'assertion' => 'asynchronous',
        'domain_release' => 'synchronous',
        'cpu_release_after_fabric_cycles' => 4,
        'cpu_clock_domain' => canonical_project.dig('cpu', 'clock_domain'),
        'domains' => canonical_project.fetch('clock_domains').keys.sort
      },
      'sideband_links' => provider_sideband_links(enabled, entries)
    }
    config['project_resolution'].merge!(
      'cpu' => deep_copy(canonical_project.fetch('cpu')),
      'clock_domains' => deep_copy(canonical_project.fetch('clock_domains')),
      'memories' => deep_copy(canonical_project.fetch('memories')),
      'software_contract' => software_contract,
      'simulation_contract' => deep_copy(canonical_project.fetch('simulation'))
    )
    compiler_config = deep_copy(config)
    compiler_config['schema'] = 1
    SocgenProjectResolution.build(
      'resolution_schema' => SocgenProjectResolution::SCHEMA,
      'project' => canonical_project,
      'canonical_project_source' => deep_copy(raw_project),
      'input_project' => input_project,
      'model' => config,
      'config' => compiler_config,
      'allocation_lock' => candidate_lock,
      'previous_lock' => previous_lock,
      'diff' => diff(previous_lock, candidate_lock),
      'sources' => config.fetch('configuration_inputs')
    )
  rescue KeyError => exception
    error("project resolution input is missing #{exception.key}", code: 'SOCGEN-E423')
  end

  def resolve_core_contract(canonical_project, system, catalog)
    SocgenCoreResolution.resolve(project: canonical_project, system: system, catalog: catalog)
  end

  def validate_boot_contract!(base)
    executable = base.fetch('regions').select { |region| region.dig('attributes', 'executable') }
    error(
      'schema-2 base profile must provide exactly one executable boot-memory target template',
      code: 'SOCGEN-E426'
    ) unless executable.length == 1
  end

  def validate_memory_catalog!(project, entries)
    project.fetch('memories').each do |name, memory|
      entry = entries[memory.fetch('type')]
      error("memory #{name} references unknown Catalog type #{memory['type']}", code: 'SOCGEN-E422') unless entry
      error("memory #{name} Catalog type #{memory['type']} is not a memory", code: 'SOCGEN-E422') unless
        entry.fetch('kind') == 'memory' && entry.dig('region', 'kind') == 'memory'
      error("memory #{name} Catalog type #{memory['type']} does not provide AXI4", code: 'SOCGEN-E422') unless
        entry.dig('interface', 'protocols').include?('axi4')
      if memory.fetch('role') == 'boot' && !entry.dig('region', 'executable')
        error("boot memory #{name} Catalog type #{memory['type']} is not executable", code: 'SOCGEN-E422')
      end
      SocgenCatalogImplementation.select(entry, memory.fetch('provider_variant'))
    end
  end

  def software_source_inputs(root, project)
    software = project.fetch('software')
    [software.fetch('startup'), *software.fetch('sources')].map do |source|
      inside_file(File.join(root, source), root, "software source #{source}")
      source
    end
  end

  def provider_manifests_for(enabled, entries, source_bundles)
    enabled.keys.sort.filter_map do |name|
      instance = enabled.fetch(name)
      entry = entries.fetch(instance.fetch('type'))
      selected_implementation(instance, entry, source_bundles).fetch('manifest')
    end.uniq
  end

  # Boot memory remains backed by the project base target until the base
  # profile is retired, so it is not present in +enabled+. Select every memory
  # implementation here as well; uniq at the call site removes data-memory
  # duplicates while preserving the boot-memory source contract.
  def memory_provider_manifests_for(project, entries, source_bundles)
    project.fetch('memories').keys.sort.filter_map do |name|
      memory = project.fetch('memories').fetch(name)
      entry = entries[memory.fetch('type')]
      error("memory #{name} references unknown Catalog type #{memory['type']}", code: 'SOCGEN-E422') unless entry
      selected_implementation(memory, entry, source_bundles).fetch('manifest')
    end.uniq
  end

  def region_attributes(entry, instance)
    attributes = SocgenResolution::CatalogCapabilities.region_attributes(entry)
    return attributes unless entry.fetch('kind') == 'memory' && instance.key?('cacheable')

    attributes.merge('cacheable' => instance.fetch('cacheable'))
  end

  def selected_implementation(instance, entry, source_bundles = nil)
    requested = instance['provider_variant']
    contract = SocgenCatalogImplementation.contract(entry)
    if requested && !contract.fetch('variants').key?(requested)
      error("peripheral #{instance['type']} has unknown provider_variant #{requested}",
            code: 'SOCGEN-E422')
    end
    selected = SocgenCatalogImplementation.select(entry, requested)
    source_bundle = selected.fetch('source_bundle')
    manifest = source_bundles && SocgenSourceBundleLoader.manifest(source_bundles, source_bundle)
    {
      'name' => selected.fetch('name'),
      'provider' => selected.dig('providers', 'rtl'),
      'providers' => deep_copy(selected.fetch('providers')),
      'manifest' => manifest, 'source_bundle' => source_bundle,
      'adapter_contract' => deep_copy(contract.fetch('adapter_contract')),
      'software_adapter' => contract.fetch('software_adapter')
    }
  end

  def provider_sideband_links(enabled, entries)
    links = enabled.keys.sort.flat_map do |source_name|
      source = enabled.fetch(source_name)
      entry = entries.fetch(source.fetch('type'))
      overrides = source.fetch('connections', {})
      SocgenCatalogImplementation.contract(entry).dig('adapter_contract', 'default_connections').filter_map do |connection|
        explicit_peer = overrides[connection.fetch('from')]
        peers = if explicit_peer
                  [explicit_peer.split('.', 2).fetch(0)]
                else
                  enabled.select { |_name, instance| instance.fetch('type') == connection.fetch('to_type') }.keys.sort
                end
        next if peers.empty?
        error("sideband #{source_name}.#{connection['from']} has ambiguous peer type #{connection['to_type']}",
              code: 'SOCGEN-E422') unless peers.length == 1
        destination = explicit_peer || "#{peers.fetch(0)}.#{connection.fetch('to')}"
        {
          'kind' => connection.fetch('kind'),
          'from' => "#{source_name}.#{connection.fetch('from')}",
          'to' => destination,
          'cdc' => 'auto'
        }
      end
    end
    error('resolved sideband links contain duplicates', code: 'SOCGEN-E422') unless links.uniq.length == links.length
    links
  end

  def allocate_addresses(project, enabled, entries, base_regions, old_lock, address_width)
    pools = project.fetch('address_pools')
    error('project.address_pools must not be empty', code: 'SOCGEN-E423') if pools.empty?
    requests = enabled.flat_map do |name, instance|
      entry = entries.fetch(instance.fetch('type'))
      pool = instance['island'] ?
        project.dig('islands', instance['island'], 'address_pool') : entry.dig('address', 'pool')
      primary = {
        'name' => name, 'type' => instance.fetch('type'), 'island' => instance.fetch('island', ''),
        'pool' => pool, 'size' => instance.fetch('size', entry.dig('address', 'default_size')),
        'min_size' => entry.dig('address', 'alignment'),
        'alignment' => entry.dig('address', 'alignment'),
        'address' => instance.fetch('address')
      }
      aliases = instance.fetch('aliases', []).map do |alias_entry|
        primary.merge('name' => alias_entry.fetch('name'), 'address' => alias_entry.fetch('address'),
                      'type' => "#{instance.fetch('type')}_alias")
      end
      [primary, *aliases]
    end
    reserved = base_regions.map do |region|
      { 'name' => "base:#{region.fetch('name')}", 'base' => region.fetch('start'),
        'size' => region.fetch('end') - region.fetch('start') }
    end
    project.fetch('address_pools').sort.flat_map do |pool_name, pool|
      pool.fetch('reserved', []).each_with_index do |range, index|
        reserved << {
          'name' => "pool:#{pool_name}:reserved:#{index}",
          'base' => range.fetch('start'), 'size' => range.fetch('end') - range.fetch('start')
        }
      end
    end
    SocgenAddressAllocator.allocate(
      pools: pools, requests: requests, address_width: address_width,
      previous_lock: old_lock, reserved: reserved
    )
  end

  def allocate_interrupts(enabled, entries, base_interrupts, old_lock, project)
    requests = enabled.flat_map do |name, instance|
      entry = entries.fetch(instance.fetch('type'))
      next [] unless entry.dig('interrupts', 'role') == 'plic_source'
      count = entry.dig('interrupts', 'count')
      irq = instance.fetch('irq')
      error("peripheral #{name} requires an IRQ", code: 'SOCGEN-E421') if irq.fetch('mode') == 'none'
      count.times.map do |index|
        request = { 'name' => name, 'type' => instance.fetch('type'), 'irq_index' => index }
        request['irq'] = index.zero? ? irq : 'auto'
        request
      end
    end
    base_reserved = base_interrupts.to_h do |interrupt|
      key = "base:#{interrupt.fetch('name')}"
      [key, { 'source' => interrupt.fetch('source'), 'name' => key, 'irq_index' => 0,
              'type' => 'base', 'mode' => 'locked_auto' }]
    end
    combined_old = deep_copy(old_lock)
    combined_old['interrupts'] = base_reserved.merge(combined_old.fetch('interrupts', {}))
    max_source = plic_source_limit(enabled, entries)
    SocgenInterruptAllocator.allocate(
      requests: requests, max_source: max_source, previous_lock: combined_old
    )
  end

  def validate_instance_contracts(project, entries, source_bundles:, platform_profile:,
                                  declared_domains:, strict_domains:)
    counts = Hash.new(0)
    enabled_entries = []
    claimed_names = project.fetch('peripherals').keys.dup
    project.fetch('peripherals').each do |name, instance|
      type = instance.fetch('type')
      entry = entries[type]
      error("peripheral #{name} has unknown Catalog type #{type}", code: 'SOCGEN-E422') unless entry
      counts[type] += 1 if instance.fetch('enabled')
      enabled_entries << [name, entry] if instance.fetch('enabled')
      protocol = instance.fetch('protocol', entry.dig('interface', 'default_protocol'))
      error("peripheral #{name} protocol #{protocol} is not supported by #{type}", code: 'SOCGEN-E422') unless
        entry.dig('interface', 'protocols').include?(protocol)
      irq_role = entry.dig('interrupts', 'role')
      irq_mode = instance.dig('irq', 'mode')
      if irq_role == 'plic_source'
        if irq_mode == 'none' && !entry.dig('interrupts', 'optional')
          error("peripheral #{name} requires a PLIC source", code: 'SOCGEN-E421')
        end
      elsif irq_mode != 'none'
        error("peripheral #{name} interrupt role #{irq_role} cannot allocate a PLIC source",
              code: 'SOCGEN-E421')
      end
      if instance['island'] && !%w[apb3 apb4].include?(protocol)
        error("peripheral #{name} uses an island but protocol #{protocol} is not APB", code: 'SOCGEN-E425')
      end
      if !instance['island'] && %w[apb3 apb4].include?(protocol)
        error("peripheral #{name} protocol #{protocol} requires an island", code: 'SOCGEN-E425')
      end
      aliases = instance.fetch('aliases', [])
      unless aliases.empty?
        address = entry.fetch('address')
        unless address.fetch('aliases') && address.fetch('discrete_windows')
          error("peripheral #{name} type #{type} does not support discrete alias windows", code: 'SOCGEN-E425')
        end
      end
      aliases.each do |alias_entry|
        alias_name = alias_entry.fetch('name')
        if claimed_names.include?(alias_name)
          error("alias #{alias_name} conflicts with another peripheral or alias", code: 'SOCGEN-E425')
        end
        claimed_names << alias_name
      end
      validate_parameters(name, instance.fetch('parameters'), entry.fetch('parameters'))
      selected_implementation(instance, entry, source_bundles)
      validate_role_overrides(name, instance, entry, declared_domains, strict_domains, project)
      validate_connection_overrides(name, instance, entry, project.fetch('peripherals'), entries)
    end
    entries.each do |type, entry|
      count = counts[type]
      contract = entry.fetch('instances')
      error("Catalog type #{type} requires at least #{contract['min']} instances", code: 'SOCGEN-E422') if
        count < contract.fetch('min')
      error("Catalog type #{type} supports at most #{contract['max']} instances", code: 'SOCGEN-E422') if
        count > contract.fetch('max')
    end
    enabled_types = counts.select { |_type, count| count.positive? }.keys
    enabled_entries.each do |name, entry|
      missing = entry.fetch('dependencies') - enabled_types
      error("peripheral #{name} is missing Catalog dependencies: #{missing.join(',')}", code: 'SOCGEN-E422') unless
        missing.empty?
      conflicts = entry.fetch('conflicts') & enabled_types
      error("peripheral #{name} conflicts with enabled Catalog types: #{conflicts.join(',')}", code: 'SOCGEN-E422') unless
        conflicts.empty?
    end
    has_plic = enabled_entries.any? { |_name, entry| entry.fetch('system_roles').include?('interrupt_controller') }
    plic_sources = enabled_entries.select { |_name, entry| entry.dig('interrupts', 'role') == 'plic_source' }
    if !plic_sources.empty? && !has_plic
      error("PLIC source peripherals require an enabled plic: #{plic_sources.map(&:first).sort.join(',')}",
            code: 'SOCGEN-E421')
    end
    validate_cdc_policies(project, enabled_entries)
    validate_platform_requirements(project, enabled_entries, platform_profile: platform_profile) if
      project.dig('system', 'provider_backend') == 'instance_adapters'
  end

  def validate_cdc_policies(project, enabled_entries)
    entries = enabled_entries.to_h
    fabric_domain = 'fabric'
    project.fetch('peripherals').each do |name, instance|
      next unless instance.fetch('enabled')

      entry = entries.fetch(name)
      domain = resolved_clock_domain(instance, entry, project)
      island = instance['island'] && project.fetch('islands').fetch(instance.fetch('island'))
      policy = island ? island.fetch('cdc') : project.dig('system', 'default_cdc_policy')
      capability = entry.dig('clocking', 'target_local_cdc')
      if domain != fabric_domain && policy == 'direct'
        error("peripheral #{name} crosses #{fabric_domain}->#{domain} but CDC policy is direct",
              code: 'SOCGEN-E427')
      end
      if domain != fabric_domain && capability == 'unsupported'
        error("peripheral #{name} crosses #{fabric_domain}->#{domain} but its Catalog entry forbids target-local CDC",
              code: 'SOCGEN-E427')
      end
      if capability == 'required' && policy == 'direct'
        error("peripheral #{name} requires target-local CDC but CDC policy is direct", code: 'SOCGEN-E427')
      end
    end
  end

  def validate_role_overrides(name, instance, entry, declared_domains, strict_domains, project)
    instance_domain = resolved_clock_domain(instance, entry, project)
    %w[clock reset].each do |kind|
      overrides = instance.fetch("#{kind}_bindings", {})
      roles = SocgenCatalogImplementation.contract(entry).dig('adapter_contract', "#{kind}_roles")
      unknown = overrides.keys - roles
      error("peripheral #{name} has unknown #{kind} roles: #{unknown.join(',')}", code: 'SOCGEN-E427') unless
        unknown.empty?
      next unless strict_domains
      effective = provider_role_bindings(instance, entry, kind, instance_domain)
      missing = effective.values - declared_domains
      error("peripheral #{name} #{kind} bindings reference undeclared domains: #{missing.join(',')}",
            code: 'SOCGEN-E427') unless missing.empty?
    end
    return unless instance['island'] && instance.dig('clock_bindings', 'bus')
    island_domain = project.dig('islands', instance.fetch('island'), 'clock_domain')
    error("peripheral #{name} bus clock override must match its island domain #{island_domain}",
          code: 'SOCGEN-E427') unless instance.dig('clock_bindings', 'bus') == island_domain
  end

  def validate_connection_overrides(name, instance, entry, all_instances, entries)
    overrides = instance.fetch('connections', {})
    defaults = SocgenCatalogImplementation.contract(entry).dig('adapter_contract', 'default_connections')
                                                   .to_h { |connection| [connection.fetch('from'), connection] }
    unknown = overrides.keys - defaults.keys
    error("peripheral #{name} has unknown connection endpoints: #{unknown.join(',')}", code: 'SOCGEN-E422') unless
      unknown.empty?
    overrides.each do |endpoint, reference|
      peer_name, peer_endpoint = reference.split('.', 2)
      peer = all_instances[peer_name]
      error("peripheral #{name}.#{endpoint} references missing or disabled peer #{peer_name}", code: 'SOCGEN-E422') unless
        peer && peer.fetch('enabled')
      contract = defaults.fetch(endpoint)
      error("peripheral #{name}.#{endpoint} requires peer type #{contract['to_type']}", code: 'SOCGEN-E422') unless
        peer.fetch('type') == contract.fetch('to_type')
      error("peripheral #{name}.#{endpoint} requires peer endpoint #{contract['to']}", code: 'SOCGEN-E422') unless
        peer_endpoint == contract.fetch('to')
      error("peripheral #{name}.#{endpoint} references unknown Catalog peer type", code: 'SOCGEN-E422') unless
        entries.key?(peer.fetch('type'))
    end
  end

  def validate_platform_requirements(project, enabled_entries, platform_profile:)
    SocgenPlatformProfileValidator.validate(
      project: project, enabled_entries: enabled_entries,
      profile: platform_profile
    )
  end

  def validate_parameters(name, supplied, contracts)
    unknown = supplied.keys - contracts.keys
    error("peripheral #{name} has unknown parameters: #{unknown.join(',')}", code: 'SOCGEN-E422') unless unknown.empty?
    supplied.each do |parameter, value|
      contract = contracts.fetch(parameter)
      error("peripheral #{name}.#{parameter} is not user configurable", code: 'SOCGEN-E422') unless
        contract.fetch('user_visible')
      case contract.fetch('type')
      when 'bool'
        error("peripheral #{name}.#{parameter} must be boolean", code: 'SOCGEN-E422') unless [true, false].include?(value)
      when 'integer'
        error("peripheral #{name}.#{parameter} is out of range", code: 'SOCGEN-E422') unless
          value.is_a?(Integer) && value.between?(contract.fetch('min'), contract.fetch('max'))
      when 'enum'
        error("peripheral #{name}.#{parameter} is unsupported", code: 'SOCGEN-E422') unless
          contract.fetch('values').include?(value)
      end
    end
  end

  def validate_access(enabled, masters)
    enabled.each do |name, instance|
      unknown = instance.fetch('access') - masters
      error("peripheral #{name} ACL references unknown masters: #{unknown.join(',')}", code: 'SOCGEN-E423') unless unknown.empty?
      instance.fetch('aliases', []).each do |alias_entry|
        alias_unknown = alias_entry.fetch('access') - masters
        error("alias #{alias_entry.fetch('name')} ACL references unknown masters: #{alias_unknown.join(',')}",
              code: 'SOCGEN-E423') unless alias_unknown.empty?
      end
    end
  end

  def provider_instances(enabled, entries, source_bundles, config, address_result, interrupts)
    peripherals = config.fetch('peripherals').to_h { |entry| [entry.fetch('name'), entry] }
    enabled.keys.sort.map do |name|
      instance = enabled.fetch(name)
      entry = entries.fetch(instance.fetch('type'))
      implementation = selected_implementation(instance, entry, source_bundles)
      implementation_contract = SocgenCatalogImplementation.contract(entry)
      island = instance['island']
      target = island || name
      slot = island ? config.dig('islands', island, 'peripherals').index(name) : nil
      clock_domain = resolved_clock_domain(instance, entry, { 'islands' => config.fetch('islands') })
      parameters = entry.fetch('parameters').to_h do |parameter, contract|
        [parameter, instance.fetch('parameters').fetch(parameter, contract.fetch('default'))]
      end
      result = {
        'name' => name, 'type' => instance.fetch('type'),
        'provider' => implementation.fetch('provider'),
        'provider_variant' => implementation.fetch('name'), 'target' => target,
        'protocol' => instance.fetch('protocol', entry.dig('interface', 'default_protocol')),
        'clock_domain' => clock_domain,
        'base' => address_result.dig('allocations', name, 'base'),
        'size' => address_result.dig('allocations', name, 'size'),
        'parameters' => parameters,
        'binding' => deep_copy(implementation.fetch('adapter_contract')),
        'providers' => deep_copy(implementation.fetch('providers')).merge(
          'software' => implementation_contract.fetch('software_adapter')
        ),
        'software_binding' => SocgenSoftwareProviderRegistry.fetch(
          implementation_contract.fetch('software_adapter')
        ),
        'software_adapter' => implementation_contract.fetch('software_adapter'),
        'source_bundle' => implementation.fetch('source_bundle'),
        'provider_manifests' => implementation['manifest'] ? { 'rtl' => implementation.fetch('manifest') } : {},
        'clock_bindings' => provider_clock_bindings(instance, entry, clock_domain),
        'reset_bindings' => provider_reset_bindings(instance, entry, clock_domain),
        'connections' => deep_copy(instance.fetch('connections', {})),
        'irq_sources' => interrupts.select { |irq| irq.fetch('owner') == name }.map { |irq| irq.fetch('source') }
      }
      result['island'] = island if island
      result['local_index'] = slot if slot
      if peripherals.key?(name) && !peripherals.fetch(name).fetch('aliases', []).empty?
        result['aliases'] = deep_copy(peripherals.fetch(name).fetch('aliases'))
      end
      result
    end
  end

  def software_provider_inputs(root, enabled, entries, selftest:)
    paths = enabled.values.map do |instance|
      provider = SocgenCatalogImplementation.contract(entries.fetch(instance.fetch('type')))
                                             .fetch('software_adapter')
      SocgenSoftwareProviderRegistry.fetch(provider)
    end.flat_map { |binding| binding.fetch('sources') + binding.fetch('headers') }
    paths.concat(SocgenSoftwareProviderRegistry::SELFTEST_SUPPORT_SOURCES) if selftest
    paths.uniq.sort.each { |path| inside_file(File.join(root, path), root, "software provider input #{path}") }
  end

  def provider_clock_bindings(instance, entry, clock_domain)
    provider_role_bindings(instance, entry, 'clock', clock_domain)
  end

  def provider_reset_bindings(instance, entry, clock_domain)
    provider_role_bindings(instance, entry, 'reset', clock_domain)
  end

  def provider_role_bindings(instance, entry, kind, instance_domain)
    adapter_contract = SocgenCatalogImplementation.contract(entry).fetch('adapter_contract')
    roles = adapter_contract.fetch("#{kind}_roles")
    defaults = adapter_contract.fetch("#{kind}_defaults")
    roles.to_h do |role|
      default = defaults.fetch(role)
      [role, default == 'instance' ? instance_domain : default]
    end.merge(instance.fetch("#{kind}_bindings", {}))
  end

  def island_target(island_name, island)
    protocol = island.fetch('protocol')
    {
      'protocol' => protocol, 'data_width' => 32, 'id_width' => 0,
      'clock_domain' => island.fetch('clock_domain'),
      'provider_class' => protocol == 'apb3' ? 'typed_apb3_registers' : 'typed_apb4_registers',
      'cdc' => island.fetch('cdc') == 'target_local'
    }
  end

  def resolved_clock_domain(instance, entry, project)
    return instance.dig('clock_bindings', 'bus') if instance.dig('clock_bindings', 'bus')
    return instance.fetch('clock_domain') if instance.key?('clock_domain')
    return project.dig('islands', instance.fetch('island'), 'clock_domain') if instance['island']
    entry.dig('clocking', 'allowed_domains').first
  end

  def resolved_island(name, project, base_islands)
    return project.fetch('islands').fetch(name) if project.fetch('islands').key?(name)
    base = base_islands[name]
    error("peripheral references undefined island #{name}", code: 'SOCGEN-E425') unless base
    {
      'protocol' => base.fetch('protocol'), 'clock_domain' => base.fetch('clock_domain'),
      'address_pool' => 'peripheral', 'cdc' => 'auto'
    }
  end

  def resolve_system_roles(enabled, entries, platform_profile:)
    enabled_entries = enabled.keys.sort.map do |name|
      [name, entries.fetch(enabled.fetch(name).fetch('type'))]
    end
    roles = SocgenPlatformProfileValidator.role_instances(enabled_entries)
    SocgenPlatformProfileValidator.resolve_roles(roles, platform_profile)
  end

  def plic_source_limit(enabled, entries)
    controller_name = enabled.keys.sort.find do |name|
      entries.fetch(enabled.fetch(name).fetch('type')).fetch('system_roles').include?('interrupt_controller')
    end
    controller_name ? enabled.fetch(controller_name).fetch('parameters').fetch('source_count', 511) : 511
  end

  def assign_indices(entries, previous)
    existing = entries.select { |_name, entry| entry.key?('index') }
                      .sort_by { |_name, entry| entry.fetch('index') }.map(&:first)
    order = stable_order(entries.keys, previous, existing)
    order.each_with_index.to_h do |name, index|
      [name, deep_copy(entries.fetch(name)).merge('index' => index)]
    end
  end

  def assign_array_indices(entries, previous)
    by_name = entries.to_h { |entry| [entry.fetch('name'), entry] }
    existing = entries.select { |entry| entry.key?('index') }
                      .sort_by { |entry| entry.fetch('index') }.map { |entry| entry.fetch('name') }
    stable_order(by_name.keys, previous, existing).each_with_index.map do |name, index|
      deep_copy(by_name.fetch(name)).merge('index' => index)
    end
  end

  def stable_local_order(_island, names, previous)
    stable_order(names, previous)
  end

  def stable_order(names, previous, preferred = [])
    prior = previous.is_a?(Hash) ? previous.sort_by { |_name, index| index }.map(&:first) : []
    seed = prior + preferred
    (seed.select { |name| names.include?(name) } + (names - seed).sort).uniq
  end

  def allocation_lock(root:, project_path:, project:, catalog:, platform_profile:, source_bundles:,
                      base_sources:, address_result:,
                      interrupt_result:, config:, provider_instances:, master_instance:, system_roles:,
                      system_identity:)
    target_indices = config.fetch('targets').to_h { |name, entry| [name, entry.fetch('index')] }
    master_indices = config.fetch('masters').to_h { |entry| [entry.fetch('name'), entry.fetch('index')] }
    region_indices = config.fetch('regions').to_h { |entry| [entry.fetch('name'), entry.fetch('index')] }
    island_indices = config.fetch('islands').to_h do |name, island|
      [name, island.fetch('peripherals').each_with_index.to_h]
    end
    catalog_sources = Dir.glob(File.join(root, 'soc', 'catalog', '**', '*.yaml')).sort
    fragment_contracts = provider_instances.sort_by { |instance| instance.fetch('name') }.to_h do |instance|
      seed = instance.slice(
        'name', 'type', 'provider', 'target', 'protocol', 'clock_domain', 'base', 'size',
        'provider_variant', 'source_bundle', 'software_adapter', 'parameters', 'binding', 'providers',
        'provider_manifests', 'clock_bindings',
        'reset_bindings', 'irq_sources', 'island', 'local_index', 'aliases'
      )
      [instance.fetch('name'), {
        'adapter' => instance.dig('binding', 'adapter'),
        'adapter_abi' => instance.dig('binding', 'abi'),
        'provider' => instance.fetch('provider'),
        'seed_sha256' => digest(seed)
      }]
    end
    if master_instance
      master_seed = master_instance.slice('name', 'type', 'provider', 'parameters', 'binding')
      fragment_contracts['core'] = {
        'adapter' => master_instance.dig('binding', 'adapter'),
        'adapter_abi' => master_instance.dig('binding', 'abi'),
        'provider' => master_instance.fetch('provider'),
        'seed_sha256' => digest(master_seed)
      }
    end
    {
      'allocation_schema' => ALLOCATION_SCHEMA,
      'project' => relative(root, project_path),
      'project_sha256' => sha256(project_path),
      'base_profile' => project.fetch('base_profile'),
      'platform_profile' => {
        'name' => platform_profile.fetch('name'),
        'schema' => platform_profile.fetch('schema'),
        'version' => platform_profile.fetch('version'),
        'sha256' => sha256(platform_profile.fetch('source')),
        'schema_sha256' => sha256(platform_profile.fetch('schema_source'))
      },
      'base_sources' => base_sources.map { |path| [relative(root, path), sha256(path)] }.to_h,
      'catalog_version' => catalog.fetch('catalog_version'),
      'catalog_sources' => catalog_sources.map { |path| [relative(root, path), sha256(path)] }.to_h,
      'source_bundle_catalog' => {
        'schema' => source_bundles.fetch('schema'),
        'source' => relative(root, source_bundles.fetch('source')),
        'sha256' => sha256(source_bundles.fetch('source'))
      },
      'allocator' => {
        'address_strategy' => address_result.dig('lock', 'strategy'),
        'interrupt_strategy' => interrupt_result.dig('lock', 'strategy'),
        'deletion_policy' => 'retain_address_irq_compact_local_with_abi_change'
      },
      'address' => address_result.fetch('lock'),
      'interrupt' => interrupt_result.fetch('lock'),
      'resolved_addresses' => config.fetch('regions').sort_by { |entry| entry.fetch('name') }.to_h do |entry|
        [entry.fetch('name'), entry.slice('start', 'end', 'target')]
      end,
      'resolved_interrupts' => config.fetch('interrupts').sort_by { |entry| entry.fetch('name') }.to_h do |entry|
        [entry.fetch('name'), entry.slice('source', 'owner', 'trigger')]
      end,
      'fragment_contracts' => fragment_contracts,
      'system_roles' => system_roles,
      'system_identity' => system_identity,
      'adapter_contract' => {
        'fabric' => config.fetch('fabric').slice('protocol', 'data_width', 'local_id_width', 'target_id_width',
                                                'clock_domain'),
        'masters' => config.fetch('masters').sort_by { |entry| entry.fetch('name') }.map do |entry|
          entry.slice('name', 'protocol', 'data_width', 'id_width', 'clock_domain')
        end,
        'targets' => config.fetch('targets').sort.map do |name, entry|
          entry.slice('protocol', 'data_width', 'id_width', 'clock_domain', 'cdc').merge('name' => name)
        end
      },
      'software_abi' => project.fetch('software').slice(
        'profile', 'workload', 'xlen', 'march', 'mabi', 'image_base',
        'stress_iterations', 'stress_seed'
      ),
      'regression_contract' => project.fetch('simulation').slice(
        'default_simulator', 'timeout_cycles', 'reset_cycles', 'master_expectations'
      ),
      'indices' => {
        'masters' => master_indices, 'targets' => target_indices, 'regions' => region_indices,
        'island_peripherals' => island_indices
      }
    }
  end

  def load_allocation_lock(path)
    value = load_yaml(path, 'allocation lock')
    error('allocation lock must be a map', code: 'SOCGEN-E424') unless value.is_a?(Hash)
    error('unsupported allocation lock schema', code: 'SOCGEN-E424') unless value['allocation_schema'] == ALLOCATION_SCHEMA
    %w[address interrupt indices].each do |field|
      error("allocation lock is missing #{field}", code: 'SOCGEN-E424') unless value[field].is_a?(Hash)
    end
    value
  end

  def empty_lock
    {
      'allocation_schema' => ALLOCATION_SCHEMA,
      'address' => {}, 'interrupt' => {}, 'fragment_contracts' => {}, 'system_roles' => {},
      'system_identity' => {},
      'resolved_addresses' => {}, 'resolved_interrupts' => {},
      'adapter_contract' => {}, 'software_abi' => {}, 'regression_contract' => {},
      'indices' => { 'masters' => {}, 'targets' => {}, 'regions' => {}, 'island_peripherals' => {} }
    }
  end

  def diff(old_lock, new_lock)
    return { 'status' => 'new', 'changed' => true, 'changes' => ['initial allocation'] } if
      old_lock.fetch('project', nil).nil?
    changes = []
    categories = {
      'address' => 'address', 'resolved_addresses' => 'address',
      'interrupt' => 'irq', 'resolved_interrupts' => 'irq', 'indices' => 'local_slot_or_index',
      'fragment_contracts' => 'provider_abi', 'system_roles' => 'system_role',
      'system_identity' => 'system_identity',
      'platform_profile' => 'platform_profile',
      'source_bundle_catalog' => 'source_bundle',
      'adapter_contract' => 'adapter_chain', 'software_abi' => 'software_abi',
      'regression_contract' => 'regression_tier'
    }
    categories.each do |field, category|
      changes << category unless old_lock[field] == new_lock[field]
    end
    changes.uniq!
    { 'status' => changes.empty? ? 'unchanged' : 'changed',
      'changed' => !changes.empty?, 'changes' => changes }
  end

  def configuration_inputs(root, project_path, base_sources, catalog_root, platform_profile, source_bundles)
    paths = [project_path, File.join(root, 'soc', 'project_schema.yaml'),
             platform_profile.fetch('source'), platform_profile.fetch('schema_source'),
             source_bundles.fetch('source'),
             *base_sources, *Dir.glob(File.join(catalog_root, '**', '*.yaml'))]
    paths.uniq.sort.map { |path| relative(root, path) }
  end

  def apply_core!(config, core)
    master = config.fetch('masters').find { |entry| entry.fetch('name') == 'core' }
    error('selected base has no core master', code: 'SOCGEN-E423') unless master
    master['implementation'] = core
  end

  def bit_width(value)
    value.zero? ? 0 : value.bit_length
  end

  def digest(value)
    Digest::SHA256.hexdigest(YAML.dump(value))
  end

  def sha256(path)
    Digest::SHA256.file(path).hexdigest
  end

  def inside_file(path, root, label)
    expanded = File.expand_path(path)
    error("#{label} does not exist: #{expanded}", code: 'SOCGEN-E423') unless File.file?(expanded)
    real = File.realpath(expanded)
    error("#{label} escapes repository", code: 'SOCGEN-E423') unless
      real == root || real.start_with?("#{root}#{File::SEPARATOR}")
    real
  end

  def load_yaml(path, label)
    YAML.safe_load(File.read(path), permitted_classes: [], aliases: false)
  rescue Psych::Exception => exception
    error("invalid YAML in #{label}: #{exception.message.lines.first.strip}", code: 'SOCGEN-E423')
  end

  def relative(root, path)
    Pathname.new(path).relative_path_from(Pathname.new(root)).to_s.tr('\\', '/')
  end

  def deep_copy(value)
    Marshal.load(Marshal.dump(value))
  end

  def error(message, code: 'SOCGEN-E424')
    raise SocgenDiagnostics::Error.new(message, code: code, context: 'project resolution')
  end
end
