# frozen_string_literal: true

require_relative 'capability_planner'

# Pure topology-to-fabric planning boundary. It consumes canonical data and
# returns a serializable plan; file I/O and CLI diagnostics stay in socgen.rb.
module SocgenTopologyPlanner
  class Error < StandardError; end

  SUPPORTED_BACKENDS = %w[composition generic_fabric typed_fabric].freeze

  module_function

  def planned_backend?(backend)
    SUPPORTED_BACKENDS.include?(backend.to_s)
  end

  def plan(normalized:, adapter_catalog:, runtime_iterations:, typed_runtime:, runtime_profile: {})
    config = stringify_keys(normalized)
    fabric = require_hash(config['fabric'], 'fabric')
    masters = require_array(config['masters'], 'masters')
    targets = require_hash(config['targets'], 'targets')
    regions = require_array(config['regions'], 'regions')
    paths = require_array(config['paths'], 'paths')
    clock_domains = require_hash(config['clock_domains'], 'clock_domains')

    fabric_width = integer(fabric['data_width'], 'fabric.data_width')
    address_width = integer(fabric['address_width'], 'fabric.address_width')
    local_id_width = integer(fabric['local_id_width'], 'fabric.local_id_width')
    target_id_width = integer(fabric['target_id_width'], 'fabric.target_id_width')
    fabric_clock_domain = fabric.fetch('clock_domain', 'fabric').to_s
    planner_fabric = {
      data_width: fabric_width, local_id_width: local_id_width, target_id_width: target_id_width,
      clock_domain: fabric_clock_domain
    }

    master_plan = masters.each_with_index.map do |master, index|
      name = master.fetch('name').to_s
      endpoint = endpoint_for(master, name, 'ingress', clock_domains)
      capability_plan = adapter_catalog && plan_ingress(adapter_catalog, endpoint, planner_fabric, fabric)
      adapters = capability_plan ? capability_plan.fetch(:chain) : legacy_ingress_chain(endpoint, planner_fabric)
      adapters = adapters.reject { |adapter| adapter == 'direct' }
      performance = config.fetch('performance_contract').fetch('masters').fetch(name)
      adapters.unshift('axi_write_sanitizer') if performance.fetch('write_sanitizer_enable')
      register_slices = ['axi_register_slice'] * performance.fetch('register_slices')
      if endpoint.fetch(:protocol) == 'ahb_lite' && adapters.first == 'ahb_lite_to_axi32'
        # Cut the AXI32 boundary before width conversion.  Besides being the
        # natural protocol boundary, this prevents simulator scheduling loops
        # between adapters that drive/read a complete AXI interface in one
        # combinational process.
        adapters.insert(1, *register_slices)
      else
        adapters.concat(register_slices)
      end
      adapters = ['direct'] if adapters.empty?
      endpoint_plan(name, index, endpoint, fabric_width, local_id_width, 'ingress_adapters', adapters,
                    capability_plan)
    end

    target_plan = targets.each_with_index.map do |(name, target), index|
      endpoint = endpoint_for(target, name, 'target', clock_domains)
      capability_plan = adapter_catalog && plan_target(adapter_catalog, endpoint, planner_fabric, fabric)
      adapters = capability_plan ? capability_plan.fetch(:chain) : legacy_target_chain(endpoint, planner_fabric)
      adapters = adapters.reject { |adapter| adapter == 'direct' }
      if fabric.fetch('diagnostic_bypass_burst_limiter', false) == true
        adapters = adapters.reject { |adapter| adapter == 'axi_burst_limiter' }
      end
      performance = config.fetch('performance_contract').fetch('targets').fetch(name)
      local_stages = ['axi_register_slice'] * performance.fetch('register_slices')
      local_stages << 'axi_transaction_fifo' if performance.fetch('queue_depth').positive?
      write_stages = ['axi_b_response_slice'] * performance.fetch('b_response_slices')
      # Preserve the established register_slices/queue placement immediately
      # after an optional CDC. Existing outstanding-read profiles rely on this
      # ordering. A separately named post-limiter option is available when the
      # required boundary is specifically the limiter's downstream side.
      insertion = adapters.first == 'axi_target_cdc' ? 1 : 0
      adapters.insert(insertion, *local_stages)
      # Insert at the same boundary after the established stages, which pushes
      # those stages downstream and leaves the B-only slice closest to the
      # xbar (or immediately after a target CDC).
      adapters.insert(insertion, *write_stages)
      post_limiter_stages = ['axi_register_slice'] * performance.fetch('post_limiter_register_slices')
      limiter_index = adapters.index('axi_burst_limiter')
      post_limiter_insertion = limiter_index ? limiter_index + 1 : insertion
      adapters.insert(post_limiter_insertion, *post_limiter_stages)
      adapters = ['direct'] if adapters.empty?
      endpoint_plan(name, index, endpoint, fabric_width, target_id_width, 'target_adapters', adapters,
                    capability_plan).merge('cdc' => target.fetch('cdc', false) == true)
    end

    target_names = targets.keys
    region_names = regions.map { |region| region.fetch('name') }
    master_names = masters.map { |master| master.fetch('name') }
    region_plan = regions.each_with_index.map do |region, index|
      {
        'id' => region.fetch('name'), 'index' => index, 'target_id' => region.fetch('target'),
        'target_index' => target_names.index(region.fetch('target')),
        'start' => format('0x%08x', integer(region.fetch('start'), "region #{region.fetch('name')}.start")),
        'end' => format('0x%08x', integer(region.fetch('end'), "region #{region.fetch('name')}.end")),
        'access' => region.fetch('access')
      }
    end
    planned_paths = paths.map do |path|
      {
        'master_id' => path.fetch('master'), 'master_index' => master_names.index(path.fetch('master')),
        'region_id' => path.fetch('region'), 'region_index' => region_names.index(path.fetch('region')),
        'target_id' => path.fetch('target'), 'target_index' => target_names.index(path.fetch('target')),
        'adapter_chain' => path.fetch('bridges'), 'cdc_present' => path.fetch('cdc'),
        'cdc_required' => path.fetch('cdc_required')
      }
    end

    {
      'schema' => 1, 'config' => config.fetch('name'),
      'planner' => adapter_catalog ? 'capability_graph_v3' : 'normalized_axi',
      'adapter_catalog' => config['adapter_catalog'],
      'path_planning' => config.fetch('path_planning'),
      'implementation_status' => implementation_status(config.fetch('backend')),
      'limits' => { 'max_masters' => 8, 'max_targets' => 16, 'max_regions' => 32 },
      'fabric' => {
        'protocol' => 'axi4', 'address_width' => address_width,
        'data_width' => fabric_width, 'local_id_width' => local_id_width,
        'target_id_width' => target_id_width, 'clock_domain' => fabric_clock_domain,
        'narrow_read_duplicate_lanes' => fabric.fetch('narrow_read_duplicate_lanes', false) == true
      },
      'verification' => {
        'runtime_iterations' => runtime_iterations,
        'typed_runtime' => typed_runtime == true
      }.merge(stringify_keys(runtime_profile)),
      'performance' => config.fetch('performance_contract'),
      'masters' => master_plan, 'targets' => target_plan,
      'regions' => region_plan, 'paths' => planned_paths
    }
  rescue KeyError, TypeError, ArgumentError => error
    raise Error, error.message
  end

  def endpoint_for(raw, name, direction, clock_domains)
    clock_domain = raw.fetch('clock_domain').to_s
    domain = clock_domains.fetch(clock_domain)
    {
      name: name.to_s, direction: direction, protocol: raw.fetch('protocol').to_s,
      data_width: integer(raw.fetch('data_width'), "#{direction} #{name}.data_width"),
      id_width: integer(raw.fetch('id_width', 0), "#{direction} #{name}.id_width"),
      clock_domain: clock_domain, reset_owner: domain.fetch('source', 'soc').to_s,
      force_cdc: raw.fetch('cdc', false) == true
    }
  end

  def plan_ingress(catalog, endpoint, fabric, config_fabric)
    SocgenCapabilityPlanner.plan_ingress(catalog, endpoint, fabric, profile: config_fabric['adapter_profile'])
  rescue SocgenCapabilityPlanner::Error => error
    raise Error, error.message
  end

  def plan_target(catalog, endpoint, fabric, config_fabric)
    SocgenCapabilityPlanner.plan_target(catalog, endpoint, fabric, profile: config_fabric['adapter_profile'])
  rescue SocgenCapabilityPlanner::Error => error
    raise Error, error.message
  end

  def endpoint_plan(name, index, endpoint, fabric_width, normalized_id_width, adapter_field, adapters,
                    capability_plan)
    {
      'id' => name, 'index' => index, 'protocol' => endpoint.fetch(:protocol),
      'endpoint_data_width' => endpoint.fetch(:data_width),
      'endpoint_id_width' => endpoint.fetch(:id_width),
      'clock_domain' => endpoint.fetch(:clock_domain),
      'normalized_protocol' => 'axi4', 'normalized_data_width' => fabric_width,
      'normalized_id_width' => normalized_id_width, adapter_field => adapters,
      'capabilities' => capability_plan && stringify_keys(capability_plan[:endpoint_capabilities]),
      'planning_cost' => capability_plan && stringify_keys(capability_plan[:cost]),
      'planning_constraints' => capability_plan && stringify_keys(capability_plan[:constraints]),
      'planning_decisions' => capability_plan && stringify_keys(capability_plan[:decisions])
    }
  end

  def legacy_ingress_chain(endpoint, fabric)
    adapters = []
    adapters << 'ahb_lite_to_axi32' if endpoint.fetch(:protocol) == 'ahb_lite'
    adapters << 'axi_width_upsizer_32_to_64' if endpoint.fetch(:data_width) == 32 && fabric.fetch(:data_width) == 64
    adapters << 'axi_ingress_cdc' if endpoint.fetch(:clock_domain) != fabric.fetch(:clock_domain)
    adapters.empty? ? ['direct'] : adapters
  end

  def legacy_target_chain(endpoint, fabric)
    adapters = []
    protocol = endpoint.fetch(:protocol)
    if %w[apb3 apb4].include?(protocol)
      adapters << 'axi_burst_splitter'
      adapters << 'axi_width_downsizer_64_to_32' if fabric.fetch(:data_width) == 64
      adapters << 'axi_to_axi_lite'
      adapters << "axi_lite_to_#{protocol}_cdc"
    else
      adapters << 'axi_burst_limiter' if protocol != 'axi4' || endpoint.fetch(:data_width) < fabric.fetch(:data_width)
      adapters << 'axi_target_cdc' if endpoint.fetch(:clock_domain) != fabric.fetch(:clock_domain) || endpoint.fetch(:force_cdc)
      adapters << 'axi_width_downsizer_64_to_32' if endpoint.fetch(:data_width) == 32 && fabric.fetch(:data_width) == 64
      adapters << 'axi_to_ahb_lite' if protocol == 'ahb_lite'
      if protocol == 'axi4' && endpoint.fetch(:id_width) != fabric.fetch(:target_id_width)
        adapters << "axi_id_adapter_#{fabric.fetch(:target_id_width)}_to_#{endpoint.fetch(:id_width)}"
      end
    end
    adapters.empty? ? ['direct'] : adapters
  end

  def implementation_status(backend)
    case backend
    when 'composition' then 'normalized_fabric_and_boundary_adapters_emitted_with_legacy_fallback'
    when 'typed_fabric' then 'capability_emitted_typed_endpoint_composition'
    else 'normalized_fabric_template_emitted_endpoints_normalized_by_contract'
    end
  end

  def integer(value, label)
    return value if value.is_a?(Integer)
    Integer(value.to_s, 0)
  rescue ArgumentError, TypeError
    raise Error, "#{label} must be an integer"
  end

  def require_hash(value, label)
    raise Error, "#{label} must be a map" unless value.is_a?(Hash)
    value
  end

  def require_array(value, label)
    raise Error, "#{label} must be an array" unless value.is_a?(Array)
    value
  end

  def stringify_keys(value)
    case value
    when Hash
      value.each_with_object({}) { |(key, entry), result| result[key.to_s] = stringify_keys(entry) }
    when Array
      value.map { |entry| stringify_keys(entry) }
    else value
    end
  end
end
