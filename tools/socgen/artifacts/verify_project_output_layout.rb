#!/usr/bin/env ruby
# frozen_string_literal: true

require 'csv'
require 'digest'
require 'yaml'

root = File.expand_path('../../..', __dir__)
abort 'usage: verify_project_output_layout.rb OUT [--pending]' unless
  ARGV.length == 1 || (ARGV.length == 2 && ARGV[1] == '--pending')
out = File.expand_path(ARGV.fetch(0))
audit = File.join(out, 'audit')
%w[rtl software filelists config contracts audit simulation].each do |name|
  abort "missing output category: #{name}" unless File.directory?(File.join(out, name))
end
abort 'unexpected generated directory in organized output' if File.exist?(File.join(out, 'generated'))

rows = CSV.read(File.join(audit, 'layout.tsv'), headers: true, col_sep: "\t")
abort 'empty layout manifest' if rows.empty?
rows.each do |row|
  relative = row.fields[3]
  digest = row.fields[4]
  path = File.join(out, relative)
  abort "layout file missing: #{relative}" unless File.file?(path)
  actual = Digest::SHA256.file(path).hexdigest
  abort "layout hash mismatch: #{relative}" unless actual == digest
end

# Validate that public filelists are usable from the run root. This catches
# stale references to the generator's former `generated/` directory.
Dir.glob(File.join(out, 'filelists', '*.f')).each do |filelist|
  File.readlines(filelist, chomp: true).each_with_index do |line, index|
    value = line.strip
    next if value.empty? || value.start_with?('#', '//', '-d ')
    prefix = ['+incdir+', '-i ', '-f '].find { |option| value.start_with?(option) }
    value = value.delete_prefix(prefix) if prefix
    next if value.start_with?('-')
    next if value.start_with?('+')
    path = value.start_with?('/') ? value : File.expand_path(value, out)
    abort "filelist source missing: #{File.basename(filelist)}:#{index + 1}: #{value}" unless File.file?(path) || File.directory?(path)
  end
end

ir = YAML.safe_load_file(File.join(out, 'config', 'resolved_ir.yaml'))
ir.fetch('filelists').each do |name, contents|
  path = File.join(out, 'filelists', name)
  abort "resolved IR filelist differs from published filelist: #{name}" unless
    File.file?(path) && File.read(path) == contents
end

simulation_contract = YAML.safe_load(File.read(File.join(out, 'contracts', 'simulation_contract.yaml')),
                                     permitted_classes: [], aliases: false)
simulation_file = simulation_contract.dig('design', 'simulation_file')
build_contract = simulation_contract.dig('firmware', 'build_contract')
abort 'simulation contract points outside organized output' unless
  simulation_file && File.file?(File.join(out, simulation_file)) &&
  build_contract && File.file?(File.join(out, build_contract))

def receipt(path)
  CSV.read(path, headers: true, col_sep: "\t").to_h { |row| [row['field'], row['value']] }
end

top = receipt(File.join(out, ARGV[1] == '--pending' ? '.result.pending.tsv' : 'result.tsv'))
shared = receipt(File.join(out, 'simulation', 'result.tsv'))
abort 'top-level result is not PASS' unless top['status'] == 'PASS'
abort 'shared simulation result is not PASS' unless shared['status'] == 'PASS'
abort 'top/shared marker mismatch' unless top['marker'] == shared['marker']
mode = simulation_contract.fetch('run').fetch('mode')
abort 'simulation mode receipt mismatch' unless top['simulation_mode'] == mode && shared['simulation_mode'] == mode
artifacts = {
  'resolved_ir_sha256' => File.join(out, 'config', 'resolved_ir.yaml'),
  'design_top_sha256' => Dir.glob(File.join(out, 'rtl', '*_design_top.sv')).fetch(0)
}
if mode == 'external_axi'
  abort 'external AXI result must declare firmware as not required' unless
    top['firmware_sha256'] == 'none' && shared['firmware_elf_sha256'] == 'none'
else
  artifacts['firmware_sha256'] = File.join(out, 'simulation', 'firmware', 'firmware.elf')
end
artifacts.each do |field, path|
  abort "missing layout receipt input: #{path}" unless File.file?(path)
  abort "top-level receipt mismatch: #{field}" unless top[field] == Digest::SHA256.file(path).hexdigest
end

config = top.fetch('marker')[/\bconfig=([^ ]+)/, 1] || 'unknown'
puts "SOCGEN_PROJECT_OUTPUT_LAYOUT_PASS files=#{rows.length} config=#{config}"
