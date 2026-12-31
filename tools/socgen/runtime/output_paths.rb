#!/usr/bin/env ruby
# frozen_string_literal: true

# The project runners replace entire directories. Check all selected paths
# before deleting anything, including when output paths are overridden.
require 'fileutils'
require 'pathname'
require 'yaml'
require_relative '../lib/diagnostics'

def reject(message)
  diagnostic = SocgenDiagnostics::Error.new(message, code: 'SOCGEN-E424', context: "soc-#{ARGV.last}")
  abort "SOCGEN_CONFIG_ERROR #{diagnostic.formatted}"
end

root = Pathname.new(__dir__).join('../../..').realpath
build = root / 'build'
input, lock, generated, work, run, reports = ARGV.take(6).map { |arg| Pathname.new(arg).expand_path }
kind, simulator, action = ARGV.drop(6)
project = kind == 'project_spec'
paths = { generated: generated, work: work }
paths.merge!(run: run, reports: reports) if project
targets = case action
          when 'clean' then paths.keys
          when 'generate' then [:generated]
          when 'verify' then []
          when 'sim', 'build' then [:work]
          when 'synth' then [:reports]
          when 'run' then project ? %i[generated work run] : %i[generated work]
          else reject "unknown output action: #{action}"
          end
if (targets & %i[work run]).any? && !%w[verilator xsim].include?(simulator)
  reject 'SOCGEN_SIMULATOR must be verilator or xsim'
end

def contains?(dir, path)
  path == dir || path.to_s.start_with?("#{dir}/")
end

def check_input(manifest, kind, input, root)
  reject "Missing #{manifest}. Run make soc-generate first." unless manifest.file? && !manifest.symlink?
  data = YAML.safe_load_file(manifest.to_s)
  return if data.is_a?(Hash) && data['input_kind'] == kind && data['config_path'].is_a?(String) &&
            (root / data['config_path']).cleanpath == input

  reject "Selected YAML differs from #{manifest}. Check the input and output paths."
rescue Psych::Exception => e
  reject "Cannot read #{manifest}: #{e.message}"
end

protected_paths = [input, lock, build / 'workspaces', build / 'socgen/locks', build / 'socgen/cache']
if project && %w[generate run].include?(action)
  reject "Unsafe allocation lock: #{lock}" if lock == input || lock.ascend.any?(&:symlink?) ||
    (lock.exist? && !lock.file?)
end
protected_paths << Pathname.new(ENV['SOCGEN_CACHE_ROOT']).expand_path unless ENV['SOCGEN_CACHE_ROOT'].to_s.empty?
targets.each do |key|
  path = paths.fetch(key)
  unsafe = !contains?(build, path) || path == build ||
           protected_paths.any? { |item| contains?(path, item) || contains?(item, path) } ||
           paths.any? { |other, item| key != other && (contains?(path, item) || contains?(item, path)) } ||
           path.ascend.any?(&:symlink?)
  reject "Unsafe #{key} path: #{path}. Use a separate directory below build/." if unsafe
  next unless path.exist?
  reject "Expected a directory: #{path}" unless path.directory?
  next if path.empty?

  # Runners mark their own output trees before invoking the compiler so that
  # failed builds can be retried without trusting generic log filenames.
  case key
  when :generated
    check_input(path / 'lock.yaml', kind, input, root)
    next if (path / 'source_manifest.sha256').file? && (!project || (path / 'project_resolution.yaml').file?)
  when :work
    marker = path / (project ? '.socgen-project' : '.socgen-config')
    next if marker.file? && marker.readlines(chomp: true) == [simulator, generated.to_s]
  when :run
    marker = path / '.socgen-run'
    if marker.file?
      next if marker.readlines(chomp: true) == [input.to_s, simulator]
      reject "Run directory belongs to another project or simulator: #{path}"
    end
    result = path / 'result.tsv'
    if result.file? && result.readlines(chomp: true).include?("simulator\t#{simulator}")
      next if (path / 'lock.log').file?
      check_input(path / 'audit/lock.yaml', kind, input, root)
      next if (path / 'audit/layout.tsv').file?
    end
  when :reports
    marker = path / '.socgen-synth'
    next if marker.file? && marker.read.chomp == generated.to_s
    # Also recognize reports produced by the standalone Vivado command.
    log = path / 'verify.log'
    next if (path / 'design.absolute.f').file? && log.file? &&
            log.each_line.any? { |line| line.start_with?('SOCGEN_CONFIG_VERIFY_PASS ') && line.chomp.end_with?(" out=#{generated}") }
  end
  reject "Refusing to overwrite unrecognized #{key} directory: #{path}"
end

if action == 'clean'
  paths.each_value do |path|
    next unless path.exist?
    puts "Removing #{path}"
    FileUtils.remove_entry(path)
  end
  puts 'SOCGEN_CLEAN_PASS'
  exit
end
# Invalidate results before validation, including an attempt that fails before
# a simulator or Vivado starts. Never modify an unrecognized directory.
if targets.include?(:work)
  FileUtils.rm_f([work / 'PASS', work / 'result.tsv'])
end
if action == 'run' && project && run.directory?
  FileUtils.rm_f(run / 'PASS')
end
if action == 'synth'
  FileUtils.rm_f(%w[run_result.tsv result.tsv artifacts.sha256 review.log].map { |f| reports / f })
end
exit if %w[run generate].include?(action)

check_input(generated / 'lock.yaml', kind, input, root)
if project && !(input.file? && (generated / 'project.yaml').file? && FileUtils.compare_file(input, generated / 'project.yaml'))
  reject 'Project YAML has changed. Check SOCGEN_OUT and run make soc-generate.'
end
if project && lock.file?
  begin
    # The archive uses a relocatable project path. All allocation fields,
    # including the digest of the accepted project, must still match.
    allocation = YAML.safe_load_file(lock.to_s)
    archived = YAML.safe_load_file((generated / 'allocation_lock.yaml').to_s)
    unless allocation.is_a?(Hash) && allocation.merge('project' => 'project.yaml') == archived
      reject 'Allocation lock differs from the generated project. Review the diff and run make soc-generate.'
    end
  rescue Psych::Exception, SystemCallError => e
    reject "Cannot check the allocation lock: #{e.message}"
  end
end
if action == 'sim' && !(work / 'BUILD_PASS').file?
  reject "No completed build in #{work}. Run make soc-build first."
end
if action == 'synth'
  FileUtils.mkdir_p(reports)
  (reports / '.socgen-synth').write("#{generated}\n")
end
