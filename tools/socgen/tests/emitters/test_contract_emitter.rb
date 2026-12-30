#!/usr/bin/env ruby
# frozen_string_literal: true

require 'fileutils'
require 'open3'
require_relative '../../lib/compiler/resolved_ir'
require_relative '../../lib/emitters/contract_emitter'

ROOT = File.expand_path('../../../..', __dir__)
GENERATOR = File.join(ROOT, 'tools', 'socgen', 'socgen.rb')
OUT = File.join(ROOT, 'build', 'socgen_test', 'contract_emitter')
CONFIGS = %w[topology].freeze

FileUtils.rm_rf(OUT)
replayed_files = 0
CONFIGS.each do |name|
  out = File.join(OUT, name)
  config = File.join(ROOT, 'soc', 'configs', "#{name}.yaml")
  output, status = Open3.capture2e('ruby', GENERATOR, '--config', config, '--out', out)
  abort "#{name} contract fixture generation failed:\n#{output}" unless status.success?

  ir = SocgenResolvedIR.load(File.join(out, 'resolved_ir.yaml'))
  emission = SocgenContractEmitter.emit(ir)
  abort "#{name} contract emitter mutated frozen IR" unless ir.frozen?
  expected_files = [
    "#{name}_pkg.sv", "#{name}_smoke.sv", "#{name}_wiring_contract.sv",
    "#{name}_target_instance_contract.sv", "#{name}_control_binding_contract.sv"
  ]
  abort "#{name} contract emitter file set mismatch" unless emission.fetch(:file_names) == expected_files
  expected_files.each do |file|
    generated = File.binread(File.join(out, 'generated', file))
    abort "#{name} contract saved-IR replay differs for #{file}" unless generated == emission.fetch(file)
    replayed_files += 1
  end
end

puts "SOCGEN_CONTRACT_EMITTER_PASS configs=#{CONFIGS.length} files=#{replayed_files} saved_ir_replay=1"
