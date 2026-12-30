#!/usr/bin/env ruby
# frozen_string_literal: true

require 'fileutils'
require 'open3'
require 'yaml'
require_relative '../../lib/compiler/semantic_validator'

ROOT = File.expand_path('../../../..', __dir__)
OUT = File.join(ROOT, 'build', 'socgen_test', 'semantic_validator')
GENERATOR = File.join(ROOT, 'tools', 'socgen', 'socgen.rb')

FileUtils.rm_rf(OUT)
FileUtils.mkdir_p(OUT)
config_path = File.join(ROOT, 'soc', 'configs', 'topology.yaml')
output, status = Open3.capture2e('ruby', GENERATOR, '--config', config_path, '--out', OUT)
abort "fixture generation failed:\n#{output}" unless status.success?
valid = YAML.safe_load(File.read(File.join(OUT, 'normalized.yaml')), permitted_classes: [], aliases: false)
abort 'valid semantic fixture failed' unless SocgenSemanticValidator.validate!(valid)

negative_cases = {
  'master_clock' => lambda { |value| value['masters'][0]['clock_domain'] = 'missing' },
  'region_target' => lambda { |value| value['regions'][0]['target'] = 'missing' },
  'region_access' => lambda { |value| value['regions'][0]['access'] = ['missing'] },
  'path_target' => lambda { |value| value['paths'][0]['target'] = 'missing' },
  'overlap' => lambda { |value| value['regions'][1]['start'] = value['regions'][0]['start'] }
}
negative_cases.each do |label, mutation|
  invalid = Marshal.load(Marshal.dump(valid))
  mutation.call(invalid)
  begin
    SocgenSemanticValidator.validate!(invalid)
    abort "semantic negative #{label} unexpectedly passed"
  rescue SocgenSemanticValidator::Error
    nil
  end
end

puts "SOCGEN_SEMANTIC_VALIDATOR_PASS positive=1 negatives=#{negative_cases.length}"
