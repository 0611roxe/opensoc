#!/usr/bin/env ruby
# frozen_string_literal: true

require 'csv'
require 'digest'
require 'open3'
require 'pathname'
require 'yaml'

ROOT = File.expand_path('../..', __dir__)
CLI = File.join(ROOT, 'tools', 'socgen', 'socgen.rb')

allow_verilator_only = ARGV.delete('--allow-verilator-only')
abort 'usage: verify_soc_release.rb [--allow-verilator-only] RELEASE_DIR' unless ARGV.length == 1

release = File.realpath(ARGV.fetch(0))
design = File.join(release, 'design')
result_path = File.join(release, 'evidence', 'result.tsv')
artifact_manifest = File.join(release, 'evidence', 'manifests', 'artifact_manifest.tsv')

def tsv_map(path)
  abort "missing release receipt: #{path}" unless File.file?(path)
  rows = CSV.read(path, col_sep: "\t")
  abort "invalid release receipt: #{path}" unless rows.shift == %w[field value] &&
    rows.all? { |row| row.length == 2 && !row[0].to_s.empty? } &&
    rows.map(&:first).uniq.length == rows.length
  rows.to_h
end

def timing_observation_pass?(result)
  return false unless result['vivado_timing'] == 'OBSERVED_MET'

  wns = Float(result.fetch('vivado_timing_wns_ns'))
  wns.finite? && wns >= 0.0
rescue KeyError, ArgumentError, TypeError
  false
end

abort 'release result is missing' unless File.file?(result_path)
result = tsv_map(result_path)
status = result.fetch('status')
allowed = allow_verilator_only ? %w[PASS VIVADO_COLLECT_PASS VERILATOR_PASS] : %w[PASS VIVADO_COLLECT_PASS]
abort "release status is not accepted: #{status}" unless allowed.include?(status)
abort "release marker is missing: #{status}" unless File.file?(File.join(release, 'evidence', status))
abort 'Verilator result is not PASS' unless result.fetch('verilator') == 'PASS'
case status
when 'PASS'
  abort 'PASS release must have vivado_cdc=PASS' unless result.fetch('vivado_cdc') == 'PASS'
  abort 'PASS release must have vivado_drc=PASS' unless result.fetch('vivado_drc') == 'PASS'
  abort 'PASS release must have met Vivado timing with a non-negative WNS' unless timing_observation_pass?(result)
  abort 'PASS release contains a contradictory VERILATOR_PASS marker' if
    File.exist?(File.join(release, 'evidence', 'VERILATOR_PASS'))
  run_result = File.join(release, 'verification', 'vivado', 'run_result.tsv')
  abort 'PASS release is missing Vivado run_result.tsv' unless File.file?(run_result)
  review = tsv_map(run_result)
  abort 'PASS release must have Vivado status REVIEW_PASS' unless review.fetch('status') == 'REVIEW_PASS'
  abort 'PASS release must have Vivado review PASS' unless review.fetch('review') == 'PASS'
when 'VIVADO_COLLECT_PASS'
  abort 'VIVADO_COLLECT_PASS release must have vivado_cdc=COLLECT_PASS' unless
    result.fetch('vivado_cdc') == 'COLLECT_PASS'
  abort 'VIVADO_COLLECT_PASS release must have vivado_drc=PASS' unless result.fetch('vivado_drc') == 'PASS'
  abort 'VIVADO_COLLECT_PASS release must have met Vivado timing with a non-negative WNS' unless
    timing_observation_pass?(result)
  run_result = File.join(release, 'verification', 'vivado', 'run_result.tsv')
  abort 'VIVADO_COLLECT_PASS release is missing Vivado run_result.tsv' unless File.file?(run_result)
  review = tsv_map(run_result)
  abort 'VIVADO_COLLECT_PASS release must have Vivado status COLLECT_PASS' unless
    review.fetch('status') == 'COLLECT_PASS'
  abort 'VIVADO_COLLECT_PASS release must remain explicitly NOT_REVIEWED' unless
    review.fetch('review') == 'NOT_REVIEWED'
  abort 'VIVADO_COLLECT_PASS release contains a contradictory PASS marker' if
    File.exist?(File.join(release, 'evidence', 'PASS'))
when 'VERILATOR_PASS'
  abort 'VERILATOR_PASS release must have vivado_cdc=SKIPPED' unless
    result.fetch('vivado_cdc') == 'SKIPPED'
  abort 'VERILATOR_PASS release must have vivado_timing=SKIPPED' unless
    result.fetch('vivado_timing') == 'SKIPPED'
  abort 'VERILATOR_PASS release must have vivado_drc=SKIPPED' unless
    result.fetch('vivado_drc') == 'SKIPPED'
  abort 'Vivado SKIPPED marker is missing' unless
    File.file?(File.join(release, 'verification', 'vivado', 'SKIPPED'))
  abort 'VERILATOR_PASS release contains a contradictory PASS marker' if
    File.exist?(File.join(release, 'evidence', 'PASS'))
end

output, verify_status = Open3.capture2e('ruby', CLI, 'verify', '--out', design, chdir: ROOT)
abort "native design verification failed:\n#{output}" unless verify_status.success?
{
  'lock_sha256' => 'lock.yaml', 'allocation_lock_sha256' => 'allocation_lock.yaml',
  'simulation_contract_sha256' => 'generated/simulation_contract.yaml'
}.each do |field, relative|
  abort "release #{field} does not match the design" unless
    result[field] == Digest::SHA256.file(File.join(design, relative)).hexdigest
end

# Byte inventories detect corruption; the receipts must also describe the same
# successful simulation and the firmware actually delivered with this design.
contract = YAML.safe_load_file(File.join(design, 'generated/simulation_contract.yaml'), aliases: false)
simulation = File.join(release, 'verification/verilator')
build = tsv_map(File.join(simulation, 'build_result.tsv'))
run = tsv_map(File.join(simulation, 'result.tsv'))
%w[PASS BUILD_PASS].each do |name|
  path = File.join(simulation, name)
  abort "missing Verilator success marker: #{name}" unless File.file?(path) && File.read(path).strip == 'PASS'
end
expected = {
  'status' => 'PASS', 'simulator' => 'verilator',
  'simulation_mode' => contract.fetch('run').fetch('mode'),
  'simulation_contract_sha256' => result.fetch('simulation_contract_sha256'),
  'generated_lock_sha256' => result.fetch('lock_sha256')
}
[build, run].each do |receipt|
  expected.each do |field, value|
    abort "Verilator receipt mismatch: #{field}" unless receipt[field] == value
  end
end
abort 'Verilator build targets a different design' unless
  build['config'] == contract['config'] && build['top'] == contract.dig('design', 'simulation_top_module')
%w[simulator_version filelist_sha256 compile_contract_sha256 firmware_elf_sha256 firmware_mem_sha256].each do |field|
  abort "Verilator build/run mismatch: #{field}" unless build[field] && build[field] == run[field]
end
marker = run.fetch('marker', '')
log = File.join(release, 'evidence/logs/verilator_run.log')
abort 'Verilator run marker does not match its contract/log' unless
  marker.start_with?(contract.fetch('result').fetch('pass_marker') + ' ') &&
  marker.split.include?("config=#{contract['config']}") && marker.split.include?("seed=#{run['seed']}") &&
  File.file?(log) && File.readlines(log, chomp: true).include?(marker)

def check_digest(receipt, field, path)
  abort "missing release artifact: #{path}" unless File.file?(path)
  abort "release artifact receipt mismatch: #{field}" unless receipt[field] == Digest::SHA256.file(path).hexdigest
end

firmware = File.join(release, 'firmware')
check_digest(run, 'firmware_mem_sha256', File.join(firmware, 'deploy/firmware.mem'))
if contract.dig('run', 'mode') == 'external_axi'
  abort 'external AXI release unexpectedly declares firmware ELF' unless run['firmware_elf_sha256'] == 'none'
else
  check_digest(run, 'firmware_elf_sha256', File.join(firmware, 'deploy/firmware.elf'))
  image = tsv_map(File.join(firmware, 'reports/firmware_manifest.tsv'))
  project_image = tsv_map(File.join(firmware, 'reports/project_firmware_manifest.tsv'))
  abort 'project firmware receipt is not PASS' unless project_image['status'] == 'PASS'
  abort 'project firmware receipt targets a different configuration' unless project_image['config'] == contract['config']
  abort 'firmware receipts disagree' unless image.all? { |field, value| project_image[field] == value }
  check_digest(project_image, 'generated_lock_sha256', File.join(design, 'lock.yaml'))
  check_digest(project_image, 'build_contract_sha256', File.join(design, 'generated/build_contract.yaml'))
  %w[elf mem bin].each do |extension|
    check_digest(image, "#{extension}_sha256", File.join(firmware, "deploy/firmware.#{extension}"))
  end
  check_digest(image, 'elf_contract_sha256', File.join(firmware, 'reports/firmware_elf_contract.tsv'))
end

abort 'artifact manifest is missing' unless File.file?(artifact_manifest)
rows = CSV.read(artifact_manifest, headers: true, col_sep: "\t")
abort 'artifact manifest header is invalid' unless rows.headers == %w[path size sha256]
listed = []
rows.each do |row|
  relative = row.fetch('path')
  path = Pathname.new(relative)
  abort "unsafe artifact path: #{relative}" if path.absolute? || path.cleanpath.to_s.start_with?('../')
  file = File.join(release, relative)
  abort "artifact is missing: #{relative}" unless File.file?(file)
  abort "artifact size mismatch: #{relative}" unless File.size(file) == Integer(row.fetch('size'), 10)
  abort "artifact digest mismatch: #{relative}" unless
    Digest::SHA256.file(file).hexdigest == row.fetch('sha256')
  listed << File.realpath(file)
end
abort 'artifact manifest contains duplicate paths' unless listed.uniq.length == listed.length

all_files = Dir.glob(File.join(release, '**', '*'), File::FNM_DOTMATCH).select { |path| File.file?(path) }
expected_unlisted = [File.realpath(artifact_manifest)]
unlisted = all_files.map { |path| File.realpath(path) } - listed - expected_unlisted
abort "release contains unlisted artifacts: #{unlisted.join(', ')}" unless unlisted.empty?

%w[design.f synthesis.f verilator.f vivado.f].each do |name|
  filelist = File.join(design, name)
  next unless File.file?(filelist)

  File.foreach(filelist, chomp: true) do |line|
    entry = line.strip
    path = if entry.start_with?('+incdir+')
             entry.delete_prefix('+incdir+')
           elsif entry.start_with?('-i ')
             entry.delete_prefix('-i ').strip
           elsif entry.empty? || entry.start_with?('+define+', '-d ')
             next
           else
             entry
           end
    abort "absolute path in #{name}: #{entry}" if Pathname.new(path).absolute?
  end
end

vivado_manifest = File.join(release, 'verification', 'vivado', 'artifacts.sha256')
if %w[PASS VIVADO_COLLECT_PASS].include?(status)
  abort 'Vivado artifact manifest is missing' unless File.file?(vivado_manifest)
  output, digest_status = Open3.capture2e('sha256sum', '-c', vivado_manifest, chdir: release)
  abort "Vivado artifact verification failed:\n#{output}" unless digest_status.success?
end

if status == 'PASS'
  vivado = File.join(release, 'verification', 'vivado')
  %w[policy.yaml reviewer.rb review.log].each do |name|
    abort "CDC review evidence is missing: #{name}" unless File.file?(File.join(vivado, name))
  end
  reviewer = File.join(ROOT, 'tools', 'socgen', 'artifacts', 'validate_cdc_report.rb')
  abort 'CDC reviewer identity does not match the trusted verifier' unless
    Digest::SHA256.file(File.join(vivado, 'reviewer.rb')).hexdigest == Digest::SHA256.file(reviewer).hexdigest
  # Execute the trusted repository verifier, never code supplied in a package.
  output, review_status = Open3.capture2e('ruby', reviewer, File.join(vivado, 'cdc.rpt'),
                                       File.join(vivado, 'policy.yaml'))
  abort "CDC review replay failed:\n#{output}" unless review_status.success?
  abort 'CDC review log does not match the archived report and policy' unless
    File.binread(File.join(vivado, 'review.log')) == output
end

puts "SOCGEN_SOC_RELEASE_VERIFY_PASS status=#{status} artifacts=#{rows.length} release=#{release}"
