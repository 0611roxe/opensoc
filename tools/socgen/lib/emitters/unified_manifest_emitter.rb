# frozen_string_literal: true

require 'json'

# Emits the machine-readable topology views consumed by integration scripts,
# software tooling and regression runners. Every view is derived from the same
# immutable Resolved IR and is protected by the normal generated-output lock.
module SocgenUnifiedManifestEmitter
  class Error < StandardError; end

  module_function

  def emit(ir)
    outputs = {
      'soc_manifest.json' => {
        'schema' => 1, 'config' => ir.fetch('config'), 'config_schema' => ir.fetch('config_schema'),
        'backend' => ir.fetch('backend'), 'pipeline' => ir.fetch('pipeline'),
        'fabric' => ir.fetch('fabric'),
        'counts' => {
          'masters' => ir.fetch('masters').length, 'targets' => ir.fetch('targets').length,
          'regions' => ir.fetch('regions').length, 'interrupts' => ir.fetch('interrupts').length,
          'clock_domains' => ir.fetch('clock_domains').length
        }
      },
      'soc_address_map.json' => {
        'schema' => 1, 'config' => ir.fetch('config'),
        'regions' => ir.fetch('regions').sort_by { |region| region.fetch('index') }.map do |region|
          region.slice('name', 'index', 'start', 'end', 'target', 'target_index', 'access', 'attributes')
                .merge('size' => region.fetch('end') - region.fetch('start'))
        end
      },
      'soc_irq_map.json' => {
        'schema' => 1, 'config' => ir.fetch('config'),
        'interrupts' => ir.fetch('interrupts').sort_by { |irq| [irq.fetch('source'), irq.fetch('name')] }
      },
      'soc_clock_reset_map.json' => {
        'schema' => 1, 'config' => ir.fetch('config'),
        'clock_domains' => ir.fetch('clock_domains'),
        'masters' => endpoint_domains(ir.fetch('masters')),
        'targets' => endpoint_domains(ir.fetch('targets')),
        'peripherals' => ir.fetch('peripherals').sort_by { |entry| entry.fetch('name') }.map do |entry|
          entry.slice('name', 'clock_domain', 'clock_bindings', 'reset_bindings')
        end
      },
      'soc_provider_manifest.json' => {
        'schema' => 1, 'config' => ir.fetch('config'),
        'ip_manifests' => ir.fetch('providers'),
        'master_implementations' => ir.dig('source_contract', 'master_implementations') || [],
        'instances' => ir.dig('source_contract', 'project_resolution', 'instances') || [],
        'fragment_contracts' => ir.dig('source_contract', 'project_resolution', 'fragment_contracts') || {}
      }
    }
    outputs.transform_values { |document| JSON.pretty_generate(canonical(document)) + "\n" }.freeze
  rescue KeyError => error
    raise Error, "resolved IR missing #{error.key}"
  end

  def endpoint_domains(entries)
    entries.sort_by { |entry| entry.fetch('index') }.map do |entry|
      endpoint = entry.fetch('endpoint')
      {
        'name' => entry.fetch('name'), 'index' => entry.fetch('index'),
        'clock_domain' => endpoint.fetch('clock_domain'),
        'protocol' => endpoint.fetch('protocol'), 'data_width' => endpoint.fetch('data_width'),
        'id_width' => endpoint.fetch('id_width', 0)
      }
    end
  end

  def canonical(value)
    case value
    when Hash
      value.keys.map(&:to_s).sort.to_h do |key|
        source_key = value.key?(key) ? key : key.to_sym
        [key, canonical(value.fetch(source_key))]
      end
    when Array then value.map { |entry| canonical(entry) }
    else value
    end
  end
end
