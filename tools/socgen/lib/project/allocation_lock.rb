# frozen_string_literal: true

module SocgenProjectResolver
  # Persist stable indices, allocated resources and ABI fingerprints. The
  # resolver supplies the validated project, catalogue and hardware bindings.
  module AllocationLock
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
  end
end
