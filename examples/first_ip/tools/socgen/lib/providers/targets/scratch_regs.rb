# frozen_string_literal: true

require_relative 'base'

module SocgenProviders
  class ScratchRegs < Base
    def initialize
      super(type: 'scratch_regs', protocols: %w[apb4])
    end

    def emit(instance, context)
      Fragment.new(
        bus_endpoints: [target_bus_endpoint(instance, context)],
        instances: [<<~SV.chomp]
          ocn_platform_apb4_reg_target i_#{instance.fetch('name')} (
            .clk_i(#{clock(instance, context)}),
            .rst_ni(#{reset(instance, context)}),
            .apb(#{bus(instance)})
          );
        SV
      )
    end
  end
end
