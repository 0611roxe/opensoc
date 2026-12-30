#!/usr/bin/env ruby
# frozen_string_literal: true

require_relative '../lib/artifacts/filelist_materializer'

abort 'usage: materialize_filelist.rb INPUT BASE_DIR' unless ARGV.length == 2
input, base = ARGV
begin
  $stdout.write(SocgenFilelistMaterializer.materialize(File.read(input), base_dir: base))
rescue Errno::ENOENT, SocgenFilelistMaterializer::Error => error
  warn "SOCGEN_FILELIST_MATERIALIZE_ERROR #{error.message}"
  exit 2
end
