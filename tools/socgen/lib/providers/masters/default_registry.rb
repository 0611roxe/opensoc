# frozen_string_literal: true

require_relative 'registry'
require_relative 'external_axi_master'
require_relative 'axi_master'

module SocgenMasterProviders
  module DefaultRegistry
    module_function

    def build
      Registry.new
              .register('external_axi_master', abi: 1, adapter: ExternalAxiMaster.new)
              .register('axi_master', abi: 1, adapter: AxiMaster.new)
    end
  end
end
