# frozen_string_literal: true

require_relative 'registry'
require_relative 'scratch_regs'

module SocgenProviders
  module DefaultRegistry
    def self.build
      Registry.new.register('scratch_regs', abi: 1, adapter: ScratchRegs.new)
    end
  end
end
