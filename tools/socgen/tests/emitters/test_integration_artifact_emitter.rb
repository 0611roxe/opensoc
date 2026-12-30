#!/usr/bin/env ruby
# frozen_string_literal: true

require 'fileutils'
require 'open3'
require_relative '../../lib/compiler/resolved_ir'
require_relative '../../lib/emitters/integration_artifact_emitter'

ROOT = File.expand_path('../../../..', __dir__)
GENERATOR = File.join(ROOT, 'tools', 'socgen', 'socgen.rb')
OUT = File.join(ROOT, 'build', 'socgen_test', 'integration_artifact_emitter')
CONFIGS = %w[topology].freeze

def replay(root)
  ir = SocgenResolvedIR.load(File.join(root, 'resolved_ir.yaml'))
  emission = SocgenIntegrationArtifactEmitter.emit(ir)
  emission.fetch(:file_names).each do |file|
    generated = File.binread(File.join(root, 'generated', file))
    abort "integration artifact saved-IR replay differs for #{file}" unless generated == emission.fetch(file)
  end
  emission.fetch(:file_names).length
end

FileUtils.rm_rf(OUT)
files = 0
CONFIGS.each do |name|
  out = File.join(OUT, name)
  config = File.join(ROOT, 'soc', 'configs', "#{name}.yaml")
  output, status = Open3.capture2e('ruby', GENERATOR, '--config', config, '--out', out)
  abort "#{name} integration artifact fixture generation failed:\n#{output}" unless status.success?
  files += replay(out)
end

puts "SOCGEN_INTEGRATION_ARTIFACT_EMITTER_PASS configs=#{CONFIGS.length} files=#{files} saved_ir_replay=1"
