#!/usr/bin/env ruby
# frozen_string_literal: true

require 'fileutils'
require 'open3'
require 'tmpdir'

ROOT = File.expand_path('../../../..', __dir__)
BUILD = File.join(ROOT, 'build', 'socgen')
FileUtils.mkdir_p(BUILD)

# Exercise the public Make interface without requiring either simulator.
def check_make(*args, failure: nil)
  env = ENV.keys.grep(/\A(?:SOCGEN_|MAKEFLAGS|MAKEOVERRIDES|MFLAGS)/).to_h { |key| [key, nil] }
  text, status = Open3.capture2e(env, 'make', '--no-print-directory', *args, chdir: ROOT)
  ok = failure ? !status.success? && text.include?(failure) : status.success?
  abort "Unexpected result for make #{args.join(' ')}\n#{text}" unless ok
  text
end

Dir.mktmpdir('make_commands_', BUILD) do |dir|
  out = File.join(dir, 'generated')
  work = File.join(dir, 'sim')
  lock = File.join(dir, 'allocation.yaml')
  File.write(lock, "keep\n")
  options = ["SOCGEN_OUT=#{out}", "SOCGEN_WORK=#{work}", "SOCGEN_ALLOCATION_LOCK=#{lock}"]
  # Projects can share a basename and even shadow a bundled configuration.
  selections = ['SOCGEN_CONFIG=soc/configs/topology.yaml', 'SOCGEN_PROJECT=soc/projects/topology.yaml',
                'SOCGEN_PROJECT=soc/projects/a/topology.yaml', 'SOCGEN_PROJECT=soc/projects/b/topology.yaml',
                'SOCGEN_PROJECT=soc/projects/b/topology.yml']
  paths = selections.map { |selection| check_make(selection, 'help') }
  %w[SOCGEN_OUT SOCGEN_WORK SOCGEN_RUN_OUT SOCGEN_SYNTH_OUT SOCGEN_ALLOCATION_LOCK].each do |field|
    values = paths.map { |text| text.scan(/#{field}=(\S+)/).flatten.last }
    abort "colliding defaults for #{field}" if values.include?(nil) || values.uniq.length != paths.length
  end
  check_make(*options, 'soc-validate')
  abort 'validation wrote artifacts' if File.exist?(out) || File.exist?(work)
  check_make(*options, 'soc-build', failure: 'make soc-generate')
  check_make(*options, '-j4', 'soc-generate', 'soc-verify')
  check_make(*options, 'soc-sim', failure: 'make soc-build')
  abort 'simulation attempted an implicit build' if File.exist?(work)
  check_make(*options, 'SOCGEN_CONFIG=soc/configs/fabric.yaml', 'soc-verify', failure: 'Selected YAML')
  check_make(*options, 'SOCGEN_CONFIG=soc/configs/fabric.yaml', 'soc-clean', failure: 'Selected YAML')
  check_make(*options, 'soc-synth', failure: 'requires SOCGEN_PROJECT')

  # A rejected clean must leave even the valid outputs untouched.
  [dir, out, 'build/workspaces', 'build/socgen/cache'].each do |unsafe|
    check_make(*options, "SOCGEN_WORK=#{unsafe}", 'soc-clean', failure: 'Unsafe ')
  end
  File.symlink(out, work)
  check_make(*options, 'soc-clean', failure: 'Unsafe work')
  File.unlink(work)
  Dir.mkdir(work)
  File.write(File.join(work, 'compile.log'), 'unrelated data')
  check_make(*options, 'soc-clean', failure: 'unrecognized work')
  abort 'clean partially deleted outputs' unless File.file?(File.join(out, 'lock.yaml')) &&
                                               File.file?(File.join(work, 'compile.log'))

  File.write(File.join(work, '.socgen-config'), "verilator\n#{out}\n")
  File.write(File.join(work, 'BUILD_PASS'), "stale\n")
  File.write(File.join(work, 'PASS'), 'old')
  check_make(*options, 'soc-sim', failure: 'stale simulation build')
  abort 'failed simulation retained PASS' if File.exist?(File.join(work, 'PASS'))
  check_make(*options, 'SOCGEN_SIMULATOR=xsim', 'soc-clean', failure: 'unrecognized work')
  check_make(*options, 'soc-clean')
  check_make(*options, 'soc-clean')
  abort 'unexpected clean scope' if File.exist?(out) || File.exist?(work) || File.read(lock) != "keep\n"

  # The project build and Vivado paths must not accept unrelated logs as proof
  # of ownership, even if another selected directory is safe to remove.
  reports = File.join(dir, 'reports')
  project = [*options, "SOCGEN_PROJECT=#{dir}/example.yaml", "SOCGEN_RUN_OUT=#{dir}/runs",
             "SOCGEN_SYNTH_OUT=#{reports}"]
  FileUtils.mkdir_p(File.join(work, 'firmware'))
  File.write(File.join(work, 'firmware.log'), '')
  check_make(*project, 'soc-build', failure: 'unrecognized work')
  File.write(File.join(work, '.socgen-project'), "verilator\n#{out}\n")
  Dir.mkdir(reports)
  File.write(File.join(reports, 'verify.log'), '')
  check_make(*project, 'soc-clean', failure: 'unrecognized reports')
  abort 'refused clean removed work' unless File.directory?(work)
end
puts 'SOCGEN_MAKE_COMMANDS_PASS'
