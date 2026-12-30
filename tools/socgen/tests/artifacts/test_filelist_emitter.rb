#!/usr/bin/env ruby
# frozen_string_literal: true

require 'fileutils'
require 'open3'
require_relative '../../lib/compiler/resolved_ir'
require_relative '../../lib/emitters/filelist_emitter'
require_relative '../../lib/planning/source_closure_planner'

ROOT = File.expand_path('../../../..', __dir__)
OUT = File.join(ROOT, 'build', 'socgen_test', 'filelist_emitter')
GENERATOR = File.join(ROOT, 'tools', 'socgen', 'socgen.rb')

FileUtils.rm_rf(OUT)
config = File.join(ROOT, 'soc', 'configs', 'topology.yaml')
output, status = Open3.capture2e('ruby', GENERATOR, '--config', config, '--out', OUT)
abort "fixture generation failed:\n#{output}" unless status.success?
ir = SocgenResolvedIR.load(File.join(OUT, 'resolved_ir.yaml'))
outputs = SocgenFilelistEmitter.emit(ir)
outputs.each do |name, contents|
  abort "filelist output differs for #{name}" unless File.binread(File.join(OUT, name)) == contents
end
vivado = outputs.fetch('vivado.f')
verilator = outputs.fetch('verilator.f')
abort 'Vivado filelist retained Verilator +incdir syntax' if vivado.include?('+incdir+')
abort 'Vivado filelist retained Verilator +define syntax' if vivado.include?('+define+')
abort 'topology filelists must use generated sources only' unless
  [vivado, verilator].all? { |list| list.lines.all? { |line| line.start_with?('generated/') } }
abort 'Vivado define conversion is missing' unless
  SocgenSourceClosurePlanner.resolve_vivado_sources(['+define+SOCGEN_UNIT_DEFINE'], OUT) == ['-d SOCGEN_UNIT_DEFINE']
abort 'Vivado include conversion is missing' unless
  SocgenSourceClosurePlanner.native_entries(['+incdir+generated']) == ['-i generated']


bad = Marshal.load(Marshal.dump(ir))
bad['filelists'] = { '../escape.f' => "rtl.sv\n" }
begin
  SocgenFilelistEmitter.emit(bad)
  abort 'unsafe filelist path unexpectedly passed'
rescue SocgenFilelistEmitter::Error
  nil
end

puts "SOCGEN_FILELIST_EMITTER_PASS files=#{outputs.length} native_vivado=1 native_verilator=1 negative=1"
