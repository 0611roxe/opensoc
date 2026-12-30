#!/usr/bin/env ruby
# frozen_string_literal: true

require 'optparse'
require 'fileutils'

ROOT = File.expand_path('../../..', __dir__)
SOCGEN = File.join(ROOT, 'build', 'socgen')

options = { apply: false, list: true, empty: false, cache: false, validation: false, run_objects: false }
OptionParser.new do |parser|
  parser.banner = 'Usage: manage_build_artifacts.rb [--list] [--apply --empty]'
  parser.on('--list', 'print the artifact inventory (default)') { options[:list] = true }
  parser.on('--apply', 'perform requested cleanup; required for deletion') { options[:apply] = true }
  parser.on('--empty', 'remove empty directories below build/socgen') { options[:empty] = true }
  parser.on('--cache', 'remove the rebuildable compile cache') { options[:cache] = true }
  parser.on('--validation', 'remove rebuildable objects under validation or flow_validation') { options[:validation] = true }
  parser.on('--run-objects', 'remove rebuildable simulator objects under socgen/runs') { options[:run_objects] = true }
end.parse!

abort 'build/socgen does not exist' unless Dir.exist?(SOCGEN)

def category(path)
  rel = path.delete_prefix("#{SOCGEN}/")
  base = File.basename(path)
  parts = rel.split('/')
  return 'compile-cache' if rel == 'cache' || rel.start_with?('cache/')
  return 'input-archive' if rel == 'project_inputs' || rel.start_with?('project_inputs/')
  return 'release' if rel == 'releases' || rel.start_with?('releases/')
  if parts.include?('runs')
    return 'run-rtl' if parts.include?('rtl')
    return 'run-software' if parts.include?('software')
    return 'run-filelist' if parts.include?('filelists')
    return 'run-config' if parts.include?('config')
    return 'run-contract' if parts.include?('contracts')
    return 'run-audit' if parts.include?('audit')
  end
  return 'generated-rtl' if parts.include?('generated') || parts.include?('socgen')
  return 'simulation-object' if parts.any? { |part| %w[obj verilator_obj xsim.dir .Xil].include?(part) }
  return 'validation-evidence' if rel.start_with?('flow_validation/', 'validation/')
  return 'metadata' if %w[README.md cache_cleanup_sentinel].include?(base)

  'other'
end
puts "path\ttype\tcategory\tsize_bytes"
Dir.glob(File.join(SOCGEN, '**', '*'), File::FNM_DOTMATCH).sort.each do |path|
  next if %w[. ..].include?(File.basename(path))
  type = File.directory?(path) ? 'dir' : 'file'
  size = File.file?(path) ? File.size(path) : 0
  puts "#{path.delete_prefix("#{ROOT}/")}\t#{type}\t#{category(path)}\t#{size}"
end

targets = []
targets << File.join(SOCGEN, 'cache') if options[:cache] && File.exist?(File.join(SOCGEN, 'cache'))

if options[:validation]
  %w[validation flow_validation].each do |directory|
    validation = File.join(SOCGEN, directory)
    %w[obj verilator_obj xsim.dir .Xil].each do |name|
      targets.concat(Dir.glob(File.join(validation, '**', name)))
    end
  end
end

if options[:run_objects]
  runs = File.join(SOCGEN, 'runs')
  %w[obj verilator_obj xsim.dir .Xil].each do |name|
    targets.concat(Dir.glob(File.join(runs, '**', name)))
  end
end

if options[:empty]
  targets.concat(Dir.glob(File.join(SOCGEN, '**', '*')).select { |p| File.directory?(p) && Dir.empty?(p) })
end

targets = targets.map { |path| File.expand_path(path) }.uniq
targets.reject! { |path| path == SOCGEN || path == ROOT }
if options[:cache] || options[:validation] || options[:run_objects] || options[:empty]
  puts "\ncleanup\t#{options[:apply] ? 'apply' : 'dry-run'}\ttargets=#{targets.length}"
  targets.sort_by { |p| -p.length }.each { |path| puts "REMOVE\t#{path.delete_prefix("#{ROOT}/")}" }
  unless options[:apply]
    warn 'dry-run only: add --apply to remove listed targets'
    exit 0
  end
  targets.sort_by { |p| -p.length }.each do |path|
    next unless File.exist?(path)
    FileUtils.rm_rf(path)
  end
  puts 'SOCGEN_BUILD_ARTIFACT_CLEAN_PASS'
end
