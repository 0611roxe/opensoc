# frozen_string_literal: true

require_relative 'fragment'
require_relative '../../diagnostics'

module SocgenMasterProviders
  class ExternalAxiMaster
    def validate(_instance, context)
      endpoint = context.fetch(:endpoint)
      valid = endpoint['protocol'] == 'axi4' && [32, 64].include?(endpoint['data_width']) &&
              context.fetch(:address_width) == 32 && [1, 5, 8].include?(endpoint['id_width'])
      fail_adapter('external AXI master endpoint is unsupported') unless valid
      fail_adapter('external AXI master must not select an implementation manifest') if context[:implementation]
    end

    def emit(instance, context)
      endpoint = context.fetch(:endpoint)
      Fragment.new(
        top_suffix: 'design_top', master_signal: 'master_core',
        bus_endpoints: [{
          'name' => "#{instance.fetch('name')}.bus", 'direction' => 'external_initiator',
          'protocol' => endpoint.fetch('protocol'), 'signal' => 'master_core',
          'address_width' => context.fetch(:address_width), 'data_width' => endpoint.fetch('data_width'),
          'id_width' => endpoint.fetch('id_width'), 'user_width' => endpoint.fetch('user_width', 1),
          'clock_domain' => endpoint.fetch('clock_domain', 'fabric'), 'required' => true
        }],
        ports: ['  AXI_BUS.Slave master_core']
      )
    end

    private

    def fail_adapter(message)
      raise SocgenDiagnostics::Error.new(
        message, code: 'SOCGEN-E531', context: 'external AXI master adapter',
        hint: 'select AXI4 with 32-bit addresses, 32/64-bit data and a registered ID width'
      )
    end
  end
end
