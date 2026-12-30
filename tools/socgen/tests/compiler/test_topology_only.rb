#!/usr/bin/env ruby
# frozen_string_literal: true

require 'fileutils'
require 'json'
require 'open3'
require 'rbconfig'
require 'tmpdir'
require 'yaml'

ROOT = File.expand_path('../../../..', __dir__)
BUILD = File.join(ROOT, 'build', 'socgen_test')
FileUtils.mkdir_p(BUILD)

# Run without a simulator or git on PATH. Only the Ruby executable is needed.
def compile(*args, success: true)
  result, status = Open3.capture2e(
    { 'PATH' => '' }, RbConfig.ruby, 'tools/socgen/socgen.rb', *args, chdir: ROOT
  )
  abort "unexpected compiler status for #{args.inspect}\n#{result}" unless status.success? == success
  result
end

Dir.mktmpdir('topology-', BUILD) do |dir|
  dest = File.join(dir, 'artifacts')
  compile('--config', 'soc/configs/topology.yaml', '--out', dest)
  compile('--verify', dest)
  generated = File.join(dest, 'generated')
  providers = JSON.parse(File.read(File.join(generated, 'soc_provider_manifest.json')))
  %w[instances ip_manifests master_implementations].each do |key|
    abort "unexpected provider in #{key}" unless providers.fetch(key).empty?
  end
  ir = YAML.safe_load_file(File.join(dest, 'resolved_ir.yaml'))
  abort 'unexpected register ABI' unless ir.fetch('configuration_abi').empty?
  abort 'unexpected configuration driver' unless Dir.glob(File.join(generated, '*_ocn_cfg.*')).empty?
  paths = File.readlines(File.join(dest, 'source_manifest.sha256')).map { |line| line.split.last }
  abort 'design inputs leaked into topology' if paths.any? { |path| path.start_with?('rtl/', 'software/', 'soc/ip/') }
  header = File.join(generated, 'topology.h')
  abort 'missing window address' unless File.read(header).include?('SOCGEN_REGION_WINDOW_B_START 0x20000000u')
  File.open(header, 'a') { |file| file.puts 'corrupt' }
  compile('--verify', dest, success: false)
end

puts 'SOCGEN_TOPOLOGY_ONLY_PASS providers=0 simulator_required=0 tamper_rejected=1'
