# frozen_string_literal: true

require 'csv'
require 'yaml'
require_relative 'contract_emitter'

# Emits provider, interrupt, clock, feature and externally-resolved integration
# artifacts from Resolved IR. It performs no environment or filesystem lookup.
module SocgenIntegrationArtifactEmitter
  class Error < StandardError; end

  module_function

  def emit(ir)
    providers, bindings = SocgenContractEmitter.provider_bindings(ir)
    irq_bindings, clock_bindings = SocgenContractEmitter.profile_bindings(ir)
    profiles = ir.fetch('providers').filter_map do |provider|
      profile = provider['integration_profile']
      profile ? [provider.fetch('name'), profile] : nil
    end
    files = {
      'target_contract.csv' => target_contract(ir, providers, bindings),
      'provider_capability.csv' => provider_capability(ir, providers, bindings),
      'interrupt_map.csv' => interrupt_map(ir),
      'clock_reset_map.csv' => clock_reset_map(ir),
      'feature_contract.csv' => feature_contract(ir),
      'control_binding_map.csv' => control_binding_map(ir, irq_bindings, clock_bindings),
      'integration_binding_map.csv' => integration_binding_map(ir, bindings, irq_bindings, clock_bindings)
    }
    unless profiles.empty?
      files['integration_profile.tsv'] = integration_profile(profiles)
      constraints = profiles.flat_map { |_name, profile| profile.fetch('clock_constraints', []) }
      files['profile_clocks.xdc'] = profile_clocks(profiles, constraints) unless constraints.empty?
    end
    resolution = ir.fetch('source_contract').fetch('integration_profile_resolution')
    unless resolution.empty?
      files['integration_profile_resolution.yaml'] = yaml_dump(
        'schema' => 1, 'status' => 'resolved', 'profiles' => resolution
      )
      simulation, synthesis = resolved_filelists(resolution)
      files['integration_profile_resolved.f'] = simulation
      files['integration_profile_synthesis.f'] = synthesis
    end
    names = files.keys
    files.merge(
      file_names: names,
      profile_clock_constraint_name: names.include?('profile_clocks.xdc') ? 'profile_clocks.xdc' : nil,
      profile_contract_name: names.include?('integration_profile.tsv') ? 'integration_profile.tsv' : nil,
      profile_resolution_name: names.include?('integration_profile_resolution.yaml') ? 'integration_profile_resolution.yaml' : nil,
      profile_resolution_filelist_name: names.include?('integration_profile_resolved.f') ? 'integration_profile_resolved.f' : nil,
      profile_synthesis_filelist_name: names.include?('integration_profile_synthesis.f') ? 'integration_profile_synthesis.f' : nil
    )
  rescue KeyError => error
    raise Error, "resolved IR missing #{error.key}"
  end

  def target_contract(ir, providers, bindings)
    CSV.generate do |csv|
      csv << %w[index name protocol data_width id_width clock_domain fabric_port fabric_index provider instance_module integration_owner cdc]
      ir.fetch('targets').sort_by { |entry| entry.fetch('index') }.each do |target|
        endpoint = target.fetch('endpoint')
        name = target.fetch('name')
        binding = bindings[name]
        csv << [target.fetch('index'), name, endpoint.fetch('protocol'), endpoint.fetch('data_width'),
                endpoint.fetch('id_width', 0), endpoint.fetch('clock_domain'),
                binding ? binding.fetch('fabric_port') : '', binding ? binding['fabric_index'] : '',
                providers.fetch(name, ''), binding ? binding.fetch('instance_module') : '',
                binding ? binding.fetch('integration_owner') : '', endpoint.fetch('cdc', false) ? 1 : 0]
      end
    end
  end

  def provider_capability(ir, providers, bindings)
    CSV.generate do |csv|
      csv << %w[target provider id_widths burst_types max_burst_length max_outstanding ordering posted_write response reset_owner isolation modes instance_module]
      ir.fetch('targets').sort_by { |entry| entry.fetch('index') }.each do |target|
        name = target.fetch('name')
        binding = bindings[name]
        capabilities = binding && binding['capabilities']
        if capabilities
          csv << [name, providers.fetch(name), capabilities.fetch('id_widths').join('|'),
                  capabilities.fetch('burst_types').join('|'), capabilities.fetch('max_burst_length'),
                  capabilities.fetch('max_outstanding'), capabilities.fetch('ordering'),
                  capabilities.fetch('posted_write') ? 1 : 0, capabilities.fetch('response'),
                  capabilities.fetch('reset_owner'), capabilities.fetch('isolation') ? 1 : 0,
                  capabilities.fetch('modes').join('|'), binding.fetch('instance_module')]
        else
          csv << [name, providers.fetch(name, ''), '', '', '', '', '', '', '', '', '', '',
                  binding ? binding.fetch('instance_module') : '']
        end
      end
    end
  end

  def interrupt_map(ir)
    CSV.generate do |csv|
      target = ir.fetch('backend') == 'topology_only' ? 'irq_target' : 'plic_target'
      csv << %w[name source owner clock_domain] + [target]
      ir.fetch('interrupts').each do |entry|
        csv << [entry.fetch('name'), entry.fetch('source'), entry.fetch('owner'),
                entry.fetch('clock_domain'), entry.fetch('plic_target')]
      end
    end
  end

  def clock_reset_map(ir)
    CSV.generate do |csv|
      csv << %w[domain clock reset source]
      ir.fetch('clock_domains').each do |name, domain|
        csv << [name, domain.fetch('clock'), domain.fetch('reset'), domain.fetch('source', '')]
      end
    end
  end

  def feature_contract(ir)
    cdc = ir.fetch('features').fetch('cdc')
    qos = ir.fetch('features').fetch('qos')
    CSV.generate do |csv|
      csv << %w[feature key value]
      csv << ['cdc', 'clock_ratios', cdc.fetch('clock_ratios').join('|')]
      csv << ['cdc', 'random_phase', cdc.fetch('random_phase') ? 1 : 0]
      csv << ['cdc', 'reset_matrix', cdc.fetch('reset_matrix').join('|')]
      csv << ['cdc', 'fifo_states', cdc.fetch('fifo_states').join('|')]
      csv << ['qos', 'enabled', qos.fetch('enabled') ? 1 : 0]
      csv << ['qos', 'policy', qos.fetch('policy')]
      csv << ['qos', 'levels', qos.fetch('levels')]
      csv << ['qos', 'aging_cycles', qos.fetch('aging_cycles')]
      csv << ['qos', 'runtime_config', qos.fetch('runtime_config') ? 1 : 0]
    end
  end

  def control_binding_map(ir, irq_bindings, clock_bindings)
    CSV.generate do |csv|
      csv << %w[kind index name source_or_domain owner_or_source clock_domain reset_or_target sync_chain_or_owner]
      ir.fetch('interrupts').each_with_index do |entry, index|
        binding = irq_bindings[entry.fetch('source')]
        csv << ['irq', index, entry.fetch('name'), entry.fetch('source'), entry.fetch('owner'),
                entry.fetch('clock_domain').to_s,
                binding ? binding.fetch('plic_target') : entry.fetch('plic_target'),
                binding ? binding.fetch('sync_chain').join('>') : entry.fetch('sync_chain', []).join('>')]
      end
      ir.fetch('clock_domains').each_with_index do |(name, domain), index|
        binding = clock_bindings[name.to_s]
        csv << ['clock_reset', index, name, '',
                binding ? binding.fetch('reset_owner') : domain.fetch('source', ''), '',
                domain.fetch('reset'), binding ? binding.fetch('source') : domain.fetch('source', '')]
      end
    end
  end

  def integration_binding_map(ir, bindings, irq_bindings, clock_bindings)
    CSV.generate do |csv|
      csv << %w[kind name protocol_or_source width_or_owner clock_domain reset_or_target fabric_port fabric_index module_or_sync owner]
      ir.fetch('targets').sort_by { |entry| entry.fetch('index') }.each do |target|
        endpoint = target.fetch('endpoint')
        name = target.fetch('name')
        binding = bindings[name]
        csv << ['target', name, endpoint.fetch('protocol'), endpoint.fetch('data_width'),
                endpoint.fetch('clock_domain'), binding ? binding['reset_signal'] : '',
                binding ? binding.fetch('fabric_port') : '', binding ? binding['fabric_index'] : '',
                binding ? binding.fetch('instance_module') : '',
                binding ? binding.fetch('integration_owner') : '']
      end
      ir.fetch('interrupts').each do |entry|
        binding = irq_bindings[entry.fetch('source')]
        csv << ['irq', entry.fetch('name'), entry.fetch('source'), entry.fetch('owner'),
                entry.fetch('clock_domain'), binding ? binding.fetch('plic_target') : entry.fetch('plic_target'),
                '', '', binding ? binding.fetch('sync_chain').join('>') : entry.fetch('sync_chain', []).join('>'),
                entry.fetch('owner')]
      end
      ir.fetch('clock_domains').each do |name, domain|
        binding = clock_bindings[name.to_s]
        csv << ['clock_reset', name, binding ? binding.fetch('source') : domain.fetch('source', ''),
                binding ? binding.fetch('reset_owner') : domain.fetch('source', ''), name,
                domain.fetch('reset'), '', '', domain.fetch('clock'),
                binding ? binding.fetch('reset_owner') : domain.fetch('source', '')]
      end
    end
  end

  def profile_clocks(profiles, constraints)
    lines = [
      '# Generated profile timing constraints. Do not edit.',
      '# Virtual clocks document internal domains; they are not board timing signoff.'
    ]
    constraints.each do |binding|
      name = "#{binding.fetch('domain')}_clk"
      period = format('%.3f', binding.fetch('period_ns'))
      if binding.fetch('virtual')
        lines << "create_clock -name #{name} -period #{period}"
      else
        lines << "create_clock -name #{name} -period #{period} [get_ports {#{binding.fetch('port')}}]"
      end
    end
    lines.join("\n") + "\n"
  end

  def integration_profile(profiles)
    CSV.generate(col_sep: "\t") do |csv|
      csv << %w[profile version category name root path value required]
      profiles.each do |provider_name, profile|
        version = profile.fetch('version')
        tool_value = profile.fetch('tool').to_a.map { |key, value| "#{key}=#{value}" }.join(';')
        csv << [provider_name, version, 'tool', profile.fetch('tool').fetch('simulator'), '', '', tool_value, 1]
        profile.fetch('source_roots').each do |root|
          csv << [provider_name, version, 'source_root', root.fetch('name'), '', '',
                  ["kind=#{root.fetch('kind')}", "path=#{root['path']}", "env=#{root['env']}"].join(';'),
                  root.fetch('required') ? 1 : 0]
        end
        profile.fetch('includes').each do |include_entry|
          csv << [provider_name, version, 'include', '', include_entry.fetch('root'),
                  include_entry.fetch('path'), '', 1]
        end
        profile.fetch('defines').each { |macro| csv << [provider_name, version, 'define', macro, '', '', '', 1] }
        profile.fetch('synthesis_defines').each do |macro|
          csv << [provider_name, version, 'synthesis_define', macro, '', '', '', 1]
        end
        profile.fetch('source_groups').each do |group|
          if group['filelist']
            csv << [provider_name, version, 'filelist', group.fetch('name'), group.fetch('root'),
                    group.fetch('filelist'), "base=#{group['filelist_root']}", group.fetch('required') ? 1 : 0]
          end
          group.fetch('files').each do |source|
            csv << [provider_name, version, 'source', group.fetch('name'), group.fetch('root'), source,
                    "compile=#{group.fetch('compile')}", group.fetch('required') ? 1 : 0]
          end
          group.fetch('dependencies').each do |source|
            csv << [provider_name, version, 'dependency', group.fetch('name'), group.fetch('root'), source,
                    'role=include', group.fetch('required') ? 1 : 0]
          end
        end
        profile.fetch('target_bindings').each do |binding|
          value = ["protocol=#{binding.fetch('protocol')}", "width=#{binding.fetch('data_width')}",
                   "clock=#{binding.fetch('clock_domain')}", "reset=#{binding.fetch('reset_signal')}",
                   "port=#{binding.fetch('fabric_port')}", "index=#{binding['fabric_index']}",
                   "module=#{binding.fetch('instance_module')}", "group=#{binding.fetch('source_group')}"].join(';')
          csv << [provider_name, version, 'target', binding.fetch('target'), '', '', value, 1]
        end
        profile.fetch('irq_bindings').each do |binding|
          value = ["source=#{binding.fetch('source')}", "owner=#{binding.fetch('owner')}",
                   "clock=#{binding.fetch('clock_domain')}", "plic_target=#{binding.fetch('plic_target')}",
                   "sync=#{binding.fetch('sync_chain').join('>')}"].join(';')
          csv << [provider_name, version, 'irq', binding.fetch('name'), '', '', value, 1]
        end
        profile.fetch('clock_reset_bindings').each do |binding|
          value = ["clock=#{binding.fetch('clock')}", "reset=#{binding.fetch('reset')}",
                   "source=#{binding.fetch('source')}", "reset_owner=#{binding.fetch('reset_owner')}"].join(';')
          csv << [provider_name, version, 'clock_reset', binding.fetch('domain'), '', '', value, 1]
        end
        profile.fetch('clock_constraints').each do |binding|
          value = ["period_ns=#{format('%.3f', binding.fetch('period_ns'))}",
                   "virtual=#{binding.fetch('virtual')}", "port=#{binding['port']}"].join(';')
          csv << [provider_name, version, 'clock_constraint', binding.fetch('domain'), '', '', value, 1]
        end
        profile.fetch('top_bindings').each do |top|
          value = ["module=#{top.fetch('module')}", "testbench=#{top.fetch('testbench')}",
                   "pass_marker=#{top.fetch('pass_marker')}"].join(';')
          csv << [provider_name, version, 'top', top.fetch('name'), '', '', value, 1]
        end
      end
    end
  end

  def resolved_filelists(profiles)
    simulation = []
    synthesis = []
    profiles.each do |profile|
      profile.fetch('includes').each do |include_entry|
        next unless include_entry.fetch('status', 'resolved') == 'resolved'

        path = "+incdir+#{include_entry.fetch('resolved_path')}"
        simulation << path
        synthesis << path
      end
      profile.fetch('defines').each { |macro| simulation << "-d #{macro}" }
      profile.fetch('synthesis_defines', []).each { |macro| synthesis << "-d #{macro}" }
      profile.fetch('source_groups').each do |group|
        next unless group.fetch('status') == 'resolved'

        mode = group.fetch('compile', 'simulation')
        group.fetch('files').each do |source|
          simulation << source.fetch('resolved_path') if %w[simulation both].include?(mode)
          synthesis << source.fetch('resolved_path') if %w[synthesis both].include?(mode)
        end
      end
    end
    [simulation.uniq.join("\n") + "\n", synthesis.uniq.join("\n") + "\n"]
  end

  def yaml_dump(value)
    YAML.dump(value).sub(/\A---\s*\n/, '')
  end
end
