#!/usr/bin/env ruby
# frozen_string_literal: true

require 'fileutils'
require 'open3'
require 'yaml'
require_relative '../../lib/planning/capability_planner'
require_relative '../../lib/planning/topology_planner'

ROOT = File.expand_path('../../../..', __dir__)
OUT = File.join(ROOT, 'build', 'socgen_test', 'topology_planner')
GENERATOR = File.join(ROOT, 'tools', 'socgen', 'socgen.rb')

FileUtils.rm_rf(OUT)
out = OUT
config = File.join(ROOT, 'soc/configs/topology.yaml')
output, status = Open3.capture2e('ruby', GENERATOR, '--config', config, '--out', out)
abort "topology generation failed:\n#{output}" unless status.success?
normalized = YAML.safe_load_file(File.join(out, 'normalized.yaml'))
plan = SocgenTopologyPlanner.plan(
  normalized: normalized, adapter_catalog: nil, runtime_iterations: 1, typed_runtime: false
)
abort 'master planner changed direct ingress' unless
  plan.fetch('masters').map { |entry| entry.fetch('ingress_adapters') } == [['direct']]
targets = plan.fetch('targets').to_h { |entry| [entry.fetch('id'), entry.fetch('target_adapters')] }
abort 'missing width conversion' unless targets.fetch('port_a').include?('axi_width_downsizer_64_to_32')
abort 'missing APB conversion' unless targets.fetch('port_b').include?('axi_to_axi_lite') &&
  targets.fetch('port_b').last.start_with?('axi_lite_to_apb4')
puts 'SOCGEN_TOPOLOGY_PLANNER_PASS masters=1 targets=2'
