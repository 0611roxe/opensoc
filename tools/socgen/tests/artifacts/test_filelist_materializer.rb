#!/usr/bin/env ruby
# frozen_string_literal: true

require 'tmpdir'
require_relative '../../lib/artifacts/filelist_materializer'

Dir.mktmpdir('socgen-filelist-') do |dir|
  File.write(File.join(dir, 'unit.sv'), "module unit; endmodule\n")
  Dir.mkdir(File.join(dir, 'include'))
  input = "+define+FLAG=1\n-d OTHER=2\n+incdir+include\n-i include\nunit.sv\n"
  a = SocgenFilelistMaterializer.materialize(input, base_dir: dir)
  b = SocgenFilelistMaterializer.materialize(input, base_dir: dir)
  abort 'filelist materializer is not deterministic' unless a == b
  abort 'filelist define changed' unless a.lines.first(2).map(&:chomp) == %w[+define+FLAG=1 -d\ OTHER=2]
  abort 'filelist source is not absolute' unless a.include?(File.join(dir, 'unit.sv'))
  abort 'filelist include is not absolute' unless a.scan(File.join(dir, 'include')).length == 2
  begin
    SocgenFilelistMaterializer.materialize("missing.sv\n", base_dir: dir)
    abort 'missing filelist source unexpectedly passed'
  rescue SocgenFilelistMaterializer::Error
    nil
  end
  begin
    SocgenFilelistMaterializer.materialize("--unknown\n", base_dir: dir)
    abort 'unknown filelist option unexpectedly passed'
  rescue SocgenFilelistMaterializer::Error
    nil
  end
end

puts 'SOCGEN_FILELIST_MATERIALIZER_PASS deterministic=1 paths=3 negatives=2'
