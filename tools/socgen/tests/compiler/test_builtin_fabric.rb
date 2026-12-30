# frozen_string_literal: true

require 'csv'
require 'fileutils'
require 'open3'
require 'rbconfig'
require 'tmpdir'
require 'yaml'

root = File.expand_path('../../../..', __dir__)
Dir.chdir(root) do
  FileUtils.mkdir_p('build/socgen_test')
  Dir.mktmpdir('fabric-', File.expand_path('build/socgen_test')) do |out|
    [['--config', 'soc/configs/fabric.yaml', '--out', out], ['--verify', out]].each do |args|
      log, status = Open3.capture2e(RbConfig.ruby, 'tools/socgen/socgen.rb', *args)
      abort log unless status.success?
    end

    manifest = YAML.safe_load_file('soc/ip/cdc_por.yaml')
    inputs = File.readlines(File.join(out, 'source_manifest.sha256')).map { |line| line.split.last }
    missing = ['soc/ip/cdc_por.yaml', *manifest.fetch('headers'), *manifest.fetch('sources')] - inputs
    abort "missing CDC/POR input hashes: #{missing.join(', ')}" unless missing.empty?

    %w[design.f verilator.f vivado.f].each do |file|
      paths = File.readlines(File.join(out, file), chomp: true).grep(/\.sv$/).map { |p| File.realpath(p, out) }
      abort "duplicate RTL in #{file}" unless paths.uniq == paths
      manifest.fetch('sources').each do |path|
        abort "missing #{path} in #{file}" unless paths.include?(File.realpath(path))
      end
      if file == 'design.f' && paths.any? { |path| path.include?('/sim/tb/') }
        abort 'testbench leaked into design.f'
      end
    end
    routes = CSV.read(File.join(out, 'generated/connectivity.csv'), headers: true)
    routes = routes.to_h { |row| [row['target'], row['bridge_chain'].split('|')] }
    abort 'missing AXI ingress CDC' unless routes.fetch('boot_memory').include?('axi_ingress_cdc')
    abort 'missing APB4 CDC' unless routes.fetch('registers').include?('axi_lite_to_apb4_cdc')
  end
end
puts 'SOCGEN_BUILTIN_FABRIC_PASS'
