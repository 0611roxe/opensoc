#!/usr/bin/env ruby
# frozen_string_literal: true

require 'fileutils'
require 'open3'
require_relative '../../lib/compiler/resolved_ir'
require_relative '../../lib/emitters/integration_emitter'

ROOT = File.expand_path('../../../..', __dir__)
OUT = File.join(ROOT, 'build', 'socgen_test', 'integration_emitter')
GENERATOR = File.join(ROOT, 'tools', 'socgen', 'socgen.rb')

FileUtils.rm_rf(OUT)
config = File.join(ROOT, 'soc', 'configs', 'topology.yaml')
output, status = Open3.capture2e('ruby', GENERATOR, '--config', config, '--out', OUT)
abort "fixture generation failed:\n#{output}" unless status.success?
ir = SocgenResolvedIR.load(File.join(OUT, 'resolved_ir.yaml'))
outputs = SocgenIntegrationEmitter.emit(ir)
%i[contract_name shell_name].each do |role|
  name = outputs.fetch(role)
  abort "integration output differs for #{name}" unless
    File.binread(File.join(OUT, 'generated', name)) == outputs.fetch(name)
end

bad = Marshal.load(Marshal.dump(ir))
bad['targets'] = [{ 'name' => 'a' }, { 'name' => 'b' }]
bad['providers'] = [{ 'target_bindings' => [
  { 'target' => 'a', 'protocol' => 'ahb_lite', 'fabric_port' => 'ahb_targets', 'fabric_index' => 0, 'data_width' => 32, 'id_width' => 0 },
  { 'target' => 'b', 'protocol' => 'ahb_lite', 'fabric_port' => 'ahb_targets', 'fabric_index' => 7, 'data_width' => 32, 'id_width' => 0 }
] }]
begin
  SocgenIntegrationEmitter.emit(bad)
  abort 'sparse provider binding unexpectedly passed'
rescue SocgenIntegrationEmitter::Error
  nil
end

puts "SOCGEN_INTEGRATION_EMITTER_PASS files=2 ports=#{outputs.fetch(:port_names).length} negative=1"
