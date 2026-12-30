# frozen_string_literal: true

require_relative 'resolved_ir'
require_relative '../contracts/fragment_contract'

# Canonical, immutable representation shared by the planner and emitters.
module SocgenIR
  class Error < StandardError; end

  SCHEMA = 2
  MINOR = 0

  module_function

  # Native schema-2 entry point. The resolved model may contain compiler-added
  # performance and management contracts, but its project identity and
  # allocation decisions must still be exactly those frozen by ProjectResolution.
  def build_from_project_resolution(resolution:, resolved_model:, fabric_plan: nil)
    project = string_key_copy(resolution)
    model = string_key_copy(resolved_model)
    require_hash(project, 'ProjectResolution')
    require_hash(model, 'resolved project model')
    authoritative = require_hash(project['model'], 'ProjectResolution.model')
    error('ProjectResolution model must use schema 2') unless authoritative['schema'] == 2
    error('resolved project model must use schema 2') unless model['schema'] == 2
    error('resolved project model name differs from ProjectResolution') unless
      model['name'] == authoritative['name']
    error('resolved project allocation differs from ProjectResolution') unless
      model['project_resolution'] == authoritative['project_resolution']

    build(normalized: model, fabric_plan: fabric_plan)
  end

  def build(normalized:, fabric_plan: nil)
    config = string_key_copy(normalized)
    require_hash(config, 'normalized configuration')
    plan = fabric_plan ? string_key_copy(fabric_plan) : nil
    require_hash(plan, 'fabric plan') if plan

    masters = require_array(config['masters'], 'masters')
    targets = require_hash(config['targets'], 'targets')
    regions = require_array(config['regions'], 'regions')
    paths = require_array(config['paths'], 'paths')

    master_plans = indexed_plan(plan, 'masters')
    target_plans = indexed_plan(plan, 'targets')
    region_plans = indexed_plan(plan, 'regions')
    path_plans = plan ? require_array(plan['paths'], 'fabric plan paths') : []

    project_resolution = config.fetch('project_resolution', {})
    pipeline = if project_resolution.empty?
                 {
                   'mode' => 'resolved_ir_only',
                   'allocation_policy' => 'explicit_order',
                   'emitter_input' => 'resolved_ir'
                 }
               else
                 {
                   'mode' => 'resolved_ir_only',
                   'allocation_policy' => project_resolution.fetch('address_policy'),
                   'emitter_input' => 'resolved_ir'
                 }
               end
    resolved = {
      'schema' => SCHEMA,
      'ir_schema' => { 'major' => SCHEMA, 'minor' => MINOR },
      'project_schema' => project_resolution.fetch('project_schema', config.fetch('schema')),
      'allocation_schema' => project_resolution.fetch('allocation_schema', 0),
      'catalog_schema' => project_resolution.fetch('catalog_schema', 0),
      'fragment_abi' => project_resolution.fetch('fragment_abi', SocgenFragmentContract::ABI),
      'config' => config.fetch('name'),
      'backend' => config.fetch('backend'),
      'pipeline' => pipeline,
      'fabric' => plan ? plan.fetch('fabric') : config.fetch('fabric'),
      'performance' => config.fetch('performance_contract'),
      'masters' => masters.each_with_index.map do |master, index|
        name = master.fetch('name')
        planned = master_plans[name]
        check_index(planned, index, "master #{name}") if planned
        {
          'name' => name,
          'index' => index,
          'endpoint' => master,
          'plan' => planned,
          'normalized_endpoint' => planned && normalized_endpoint(planned),
          'adapter_chain' => planned ? planned.fetch('ingress_adapters') : [],
          'performance' => config.fetch('performance_contract').fetch('masters').fetch(name),
          'accessible_region_indices' => regions.each_index.select do |region_index|
            regions[region_index].fetch('access').include?(name)
          end
        }
      end,
      'targets' => targets.each_with_index.map do |(name, target), index|
        planned = target_plans[name]
        check_index(planned, index, "target #{name}") if planned
        {
          'name' => name,
          'index' => index,
          'endpoint' => target,
          'plan' => planned,
          'normalized_endpoint' => planned && normalized_endpoint(planned),
          'adapter_chain' => planned ? planned.fetch('target_adapters') : [],
          'performance' => config.fetch('performance_contract').fetch('targets').fetch(name)
        }
      end,
      'regions' => regions.each_with_index.map do |region, index|
        planned = region_plans[region.fetch('name')]
        check_index(planned, index, "region #{region.fetch('name')}") if planned
        target_index = targets.keys.index(region.fetch('target'))
        raise Error, "region #{region.fetch('name')} references unknown target #{region.fetch('target')}" unless target_index
        region.merge('index' => index, 'target_index' => target_index)
      end,
      'paths' => paths.each_with_index.map do |path, index|
        planned = path_plans[index]
        validate_path(path, planned, index) if planned
        path.merge(
          'index' => index,
          'master_index' => masters.index { |master| master.fetch('name') == path.fetch('master') },
          'region_index' => regions.index { |region| region.fetch('name') == path.fetch('region') },
          'target_index' => targets.keys.index(path.fetch('target'))
        )
      end,
      'islands' => config.fetch('islands'),
      'peripherals' => config.fetch('peripherals'),
      'interrupts' => config.fetch('interrupts'),
      'clock_domains' => config.fetch('clock_domains'),
      'providers' => config.fetch('ip_manifests'),
      'software' => config.fetch('software'),
      'configuration_abi' => config.fetch('configuration_abi'),
      'filelists' => {},
      'config_schema' => config.fetch('schema'),
      'features' => config.fetch('features'),
      'platform' => config.fetch('platform', {}),
      'verification' => plan ? plan.fetch('verification', {}) : {},
      'source_contract' => {
        'config_sources' => config.fetch('config_sources'),
        'project_resolution' => project_resolution,
        'adapter_catalog' => config['adapter_catalog'],
        'reference_map' => config['reference_map'],
        'integration_profile_resolution' => config.fetch('integration_profile_resolution', []),
        'master_implementations' => config.fetch('master_implementations', [])
      }
    }
    SocgenResolvedIR.build(resolved)
  rescue SocgenResolvedIR::Error => error
    raise Error, error.message
  end

  def normalized_endpoint(plan)
    {
      'protocol' => plan.fetch('normalized_protocol'),
      'data_width' => plan.fetch('normalized_data_width'),
      'id_width' => plan.fetch('normalized_id_width'),
      'clock_domain' => plan.fetch('clock_domain')
    }
  end

  def indexed_plan(plan, field)
    return {} unless plan
    require_array(plan[field], "fabric plan #{field}").to_h do |entry|
      key = entry.fetch('id')
      [key, entry]
    end.tap do |entries|
      expected = require_array(plan[field], "fabric plan #{field}").length
      raise Error, "duplicate fabric plan #{field} ids" unless entries.length == expected
    end
  end

  def check_index(plan, expected, label)
    raise Error, "fabric plan is missing #{label}" unless plan
    actual = plan.fetch('index')
    raise Error, "#{label} index mismatch: normalized=#{expected} plan=#{actual}" unless actual == expected
  end

  def validate_path(path, planned, index)
    pairs = {
      'master' => 'master_id', 'region' => 'region_id', 'target' => 'target_id',
      'bridges' => 'adapter_chain', 'cdc' => 'cdc_present', 'cdc_required' => 'cdc_required'
    }
    pairs.each do |normalized_key, plan_key|
      next if path.fetch(normalized_key) == planned.fetch(plan_key)
      raise Error, "path #{index} #{normalized_key} differs from fabric plan"
    end
  end

  def require_hash(value, label)
    raise Error, "#{label} must be a map" unless value.is_a?(Hash)
    value
  end

  def require_array(value, label)
    raise Error, "#{label} must be an array" unless value.is_a?(Array)
    value
  end

  def string_key_copy(value)
    case value
    when Hash
      value.each_with_object({}) { |(key, entry), result| result[key.to_s] = string_key_copy(entry) }
    when Array
      value.map { |entry| string_key_copy(entry) }
    else
      value
    end
  end

end
