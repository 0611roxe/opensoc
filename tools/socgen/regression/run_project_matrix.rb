#!/usr/bin/env ruby
# frozen_string_literal: true

require 'yaml'
require 'fileutils'
require 'open3'
require 'csv'
require 'digest'
require_relative '../lib/project/preset_overlay'

# Cases supply data only. Every case uses the same project generator and runner.
ROOT = File.expand_path('../../..', __dir__)
abort 'usage: run_project_matrix.rb MATRIX OUT [quick|merge|release] [verilator|xsim]' unless (2..4).cover?(ARGV.length)
matrix_path, requested_out, tier, simulator = ARGV
tier ||= 'quick'
simulator ||= 'verilator'
abort 'invalid tier or simulator' unless %w[quick merge release].include?(tier) && %w[verilator xsim].include?(simulator)
out = File.expand_path(requested_out)
abort 'matrix output must be below repository build/' unless out.start_with?("#{ROOT}/build/")
matrix = YAML.safe_load_file(matrix_path)
abort 'invalid project regression matrix' unless matrix.is_a?(Hash) &&
  matrix.keys.sort == %w[cases kind schema] && matrix['schema'] == 1 &&
  matrix['kind'] == 'project_regression_matrix' && matrix['cases'].is_a?(Array) && !matrix['cases'].empty?
names = matrix.fetch('cases').map { |item| item['name'] }
abort 'invalid or duplicate case names' unless names.uniq == names && names.all? { |name| name.is_a?(String) && name.match?(/\A[a-z][a-z0-9_]*\z/) }
selected = ENV.fetch('SOCGEN_PROJECT_CASES', '').split(',')
abort "unknown matrix cases: #{(selected - names).join(',')}" unless (selected - names).empty?
cases = matrix.fetch('cases').select { |item| selected.empty? || selected.include?(item.fetch('name')) }
FileUtils.mkdir_p(out)
FileUtils.rm_f(File.join(out, 'PASS'))
FileUtils.cp(matrix_path, File.join(out, 'matrix.yaml')) unless File.expand_path(matrix_path) == File.join(out, 'matrix.yaml')
manifest = File.join(out, 'manifest.tsv')
CSV.open(manifest, 'w', col_sep: "\t") { |csv| csv << %w[case simulator seed status log_sha256] }
cases.each do |item|
  abort 'unknown matrix case fields' unless (item.keys - %w[name project seeds software]).empty?
  relative = item.fetch('project')
  abort 'unsafe matrix project' unless relative.is_a?(String) && !relative.start_with?('/') && !relative.split('/').include?('..')
  path = File.realpath(File.join(ROOT, relative))
  abort 'matrix project escapes repository' unless path.start_with?("#{ROOT}/")
  project = YAML.safe_load_file(path)
  project = SocgenPresetOverlay.expand(path, root: ROOT).fetch('project') if
    project['kind'] == 'socgen_project_overlay'
  seeds = item.fetch('seeds').fetch(tier)
  abort 'invalid matrix seeds' unless seeds.is_a?(Array) && !seeds.empty? && seeds.uniq == seeds &&
    seeds.all? { |seed| seed.is_a?(Integer) && seed.between?(0, 0xffff_ffff) }
  seeds.each do |seed|
    name = "#{item.fetch('name')}_#{seed}"
    case_out = File.join(out, name)
    FileUtils.mkdir_p(case_out)
    input = Marshal.load(Marshal.dump(project))
    input.fetch('simulation')['seed'] = seed
    input.fetch('software')['stress_seed'] = seed
    if item['software']
      settings = item.fetch('software').fetch(tier)
      abort 'invalid matrix software settings' unless settings.is_a?(Hash) &&
        (settings.keys - %w[stress_iterations]).empty?
      input.fetch('software').merge!(settings)
    end
    input_path = File.join(case_out, 'project.yaml')
    File.write(input_path, YAML.dump(input))
    log = File.join(case_out, 'console.log')
    status = File.open(log, 'w') do |stream|
      system('bash', File.join(ROOT, 'tools/socgen/runtime/run_project_boot.sh'), simulator,
             input_path, File.join(case_out, 'run'), File.join(case_out, 'allocation.lock.yaml'),
             out: stream, err: [:child, :out])
    end
    CSV.open(manifest, 'a', col_sep: "\t") do |csv|
      csv << [item.fetch('name'), simulator, seed, status ? 'PASS' : 'FAIL', Digest::SHA256.file(log).hexdigest]
    end
    abort "project matrix failed: #{name}; see #{log}" unless status
    puts "SOCGEN_PROJECT_MATRIX_CASE_PASS case=#{name} simulator=#{simulator}"
  end
end
File.write(File.join(out, 'PASS'), "PASS\n")
puts "SOCGEN_PROJECT_MATRIX_PASS tier=#{tier} simulator=#{simulator} cases=#{cases.length} out=#{out}"
