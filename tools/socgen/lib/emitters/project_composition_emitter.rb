# frozen_string_literal: true

require_relative 'project_top_emitter'
require_relative 'project_simulation_emitter'

# Joins the synthesizable instance-adapter composition with its simulation-only
# runtime checker. Both consume the same resolved project contract.
module SocgenProjectCompositionEmitter
  class Error < StandardError; end

  module_function

  def emit(ir)
    design = SocgenProjectTopEmitter.emit(ir)
    runtime = SocgenProjectSimulationEmitter.emit(ir, design[:fragment_contracts])
    {
      files: design.fetch(:files).merge(runtime.fetch(:files)),
      design_names: design.fetch(:design_names),
      simulation_names: runtime.fetch(:simulation_names),
      simulation_sources: runtime.fetch(:simulation_sources, []),
      top_name: design[:top_name], smoke_name: runtime[:smoke_name],
      artifact_names: design.fetch(:artifact_names, []),
      fragment_contracts: design[:fragment_contracts]
    }
  rescue SocgenProjectTopEmitter::Error, SocgenProjectSimulationEmitter::Error => error
    raise Error, error.message
  end

end
