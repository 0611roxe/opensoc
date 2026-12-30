# frozen_string_literal: true

require_relative 'catalog_implementation'

module SocgenResolution
  module CatalogCapabilities
    module_function

    def provider_composition(instances, entries)
      instances.values.any? do |instance|
        SocgenCatalogImplementation.contract(entries.fetch(instance.fetch('type')))
                                      .dig('adapter_contract', 'composition') == 'extended'
      end ? 'mixed' : 'basic'
    end

    def direct_target(entry:, protocol:, clock_domain:, fabric_data_width:, target_id_width:)
      supported_widths = entry.dig('interface', 'data_widths')
      data_width = supported_widths.include?(fabric_data_width) ?
        fabric_data_width : entry.dig('interface', 'default_data_width')
      id_width = protocol == 'axi4' ? [entry.dig('interface', 'default_id_width'), target_id_width].max : 0
      {
        'protocol' => protocol, 'data_width' => data_width, 'id_width' => id_width,
        'clock_domain' => clock_domain,
        'provider_class' => SocgenCatalogImplementation.contract(entry)
                                                        .dig('adapter_contract', 'provider_class'),
        'cdc' => clock_domain != 'fabric'
      }
    end

    def region_attributes(entry)
      Marshal.load(Marshal.dump(entry.fetch('region')))
    end
  end
end
