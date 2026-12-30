#!/usr/bin/env ruby
# frozen_string_literal: true

require 'csv'
require 'fileutils'
require 'open3'
require 'yaml'

ROOT = File.expand_path('../../../..', __dir__)
GENERATOR = File.join(ROOT, 'tools', 'socgen', 'socgen.rb')
OUT = File.join(ROOT, 'build', 'socgen_ir_equivalence')
METADATA = %w[lock.yaml manifest.tsv source_manifest.sha256].freeze

FileUtils.rm_rf(OUT)
FileUtils.mkdir_p(OUT)
checked_files = 0
diagnostic_rejected = 0
config_paths = [File.join(ROOT, 'soc', 'configs', 'topology.yaml')]

config_paths.each do |config_path|
  name = File.basename(config_path, '.yaml')
  runs = %w[a b].map { |run| File.join(OUT, run, name) }
  runs.each do |out|
    output, status = Open3.capture2e('ruby', GENERATOR, '--config', config_path, '--out', out)
    abort "#{name} generation failed:\n#{output}" unless status.success?
  end

  left_files = Dir.chdir(runs[0]) { Dir.glob('**/*', File::FNM_DOTMATCH).select { |path| File.file?(path) } }
  left_files.reject { |path| METADATA.include?(path) }.sort.each do |path|
    abort "#{name} non-deterministic output #{path}" unless
      File.binread(File.join(runs[0], path)) == File.binread(File.join(runs[1], path))
    checked_files += 1
  end

  ir = YAML.safe_load(File.read(File.join(runs[0], 'resolved_ir.yaml')), permitted_classes: [], aliases: false)
  normalized = YAML.safe_load(File.read(File.join(runs[0], 'normalized.yaml')), permitted_classes: [], aliases: false)
  abort "#{name} IR master count mismatch" unless ir.fetch('masters').length == normalized.fetch('masters').length
  abort "#{name} IR target count mismatch" unless ir.fetch('targets').length == normalized.fetch('targets').length
  abort "#{name} IR region count mismatch" unless ir.fetch('regions').length == normalized.fetch('regions').length

  ir.fetch('masters').each_with_index { |entry, index| abort "#{name} master index drift" unless entry.fetch('index') == index }
  ir.fetch('targets').each_with_index { |entry, index| abort "#{name} target index drift" unless entry.fetch('index') == index }
  ir.fetch('regions').each_with_index { |entry, index| abort "#{name} region index drift" unless entry.fetch('index') == index }

  address_rows = CSV.read(File.join(runs[0], 'generated', 'address_map.csv'), headers: true)
  address_rows.each_with_index do |row, index|
    region = ir.fetch('regions').fetch(index)
    expected = [index.to_s, region.fetch('name'), region.fetch('target'),
                format('0x%08x', region.fetch('start')), format('0x%08x', region.fetch('end')),
                region.fetch('access').join('|')]
    abort "#{name} address report differs from IR at row #{index}" unless row.fields == expected
  end

  connectivity_rows = CSV.read(File.join(runs[0], 'generated', 'connectivity.csv'), headers: true)
  connectivity_rows.each_with_index do |row, index|
    path = ir.fetch('paths').fetch(index)
    expected = [path.fetch('master'), path.fetch('region'), path.fetch('target'),
                path.fetch('bridges').join('|'), path.fetch('cdc') ? '1' : '0',
                path.fetch('cdc_required') ? '1' : '0']
    abort "#{name} connectivity report differs from IR at row #{index}" unless row.fields == expected
  end

  plan_path = File.join(runs[0], 'generated', 'fabric_plan.yaml')
  next unless File.file?(plan_path)
  plan = YAML.safe_load(File.read(plan_path), permitted_classes: [], aliases: false)
  plan.fetch('masters').each do |entry|
    resolved = ir.fetch('masters').fetch(entry.fetch('index'))
    abort "#{name} master plan differs from IR" unless
      resolved.fetch('name') == entry.fetch('id') && resolved.fetch('adapter_chain') == entry.fetch('ingress_adapters')
  end
  plan.fetch('targets').each do |entry|
    resolved = ir.fetch('targets').fetch(entry.fetch('index'))
    abort "#{name} target plan differs from IR" unless
      resolved.fetch('name') == entry.fetch('id') && resolved.fetch('adapter_chain') == entry.fetch('target_adapters')
  end
end

puts "SOCGEN_RESOLVED_IR_EQUIVALENCE_PASS configs=#{config_paths.length} files=#{checked_files} diagnostic_rejected=#{diagnostic_rejected}"
