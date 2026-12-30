# frozen_string_literal: true

require_relative 'compiler'
require_relative '../diagnostics'
require_relative '../emitters/fpga_emitter'
require_relative '../emitters/report_emitter'
require_relative '../emitters/software_emitter'
require_relative '../emitters/unified_manifest_emitter'

# Schedules IR-only leaf emitters and returns one immutable result. Filesystem
# materialization remains the exclusive responsibility of PublishStage.
module SocgenArtifactEmissionService
  module_function

  def call(resolved_ir)
    software = emit('software', resolved_ir, SocgenSoftwareEmitter, 'SOCGEN-E510', 'software emission')
    unified = emit(
      'unified_manifest', resolved_ir, SocgenUnifiedManifestEmitter,
      'SOCGEN-E510', 'unified manifest emission'
    )
    report = emit('report', resolved_ir, SocgenReportEmitter, 'SOCGEN-E510', 'report emission')
    platform = emit('fpga', resolved_ir, SocgenFpgaEmitter, 'SOCGEN-E810', 'FPGA platform emission')
    SocgenCompiler.deep_freeze(
      'software' => software,
      'unified_manifest' => unified,
      'report' => report,
      'platform' => platform
    )
  end

  def emit(name, ir, emitter, code, label)
    SocgenCompiler::EmitStage.call(name, ir) { |document| emitter.emit(document) }.payload
  rescue emitter::Error => error
    raise SocgenDiagnostics::Error.new(
      "#{label} failed: #{error.message}", code: code, context: 'artifact emission service',
      hint: 'fix the ResolvedIR contract before scheduling artifact emitters'
    )
  end
end
