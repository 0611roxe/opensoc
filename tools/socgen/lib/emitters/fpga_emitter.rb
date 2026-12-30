# frozen_string_literal: true

# A board package owns clock primitives, pin assignments and reset circuitry.
module SocgenFpgaEmitter
  class Error < StandardError; end

  module_function

  def emit(resolved_ir)
    return {} if resolved_ir.fetch('platform', {}).empty?

    adapter = File.expand_path('../../../../tools/platforms/fpga_emitter.rb', __dir__)
    raise Error, 'board support requires tools/platforms/fpga_emitter.rb in the workspace' unless File.file?(adapter)
    require adapter
    unless defined?(SocgenBoardEmitter) && SocgenBoardEmitter.respond_to?(:emit)
      raise Error, 'board adapter must define SocgenBoardEmitter.emit(ir)'
    end
    SocgenBoardEmitter.emit(resolved_ir)
  end
end
