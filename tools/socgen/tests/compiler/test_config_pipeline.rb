#!/usr/bin/env ruby
# frozen_string_literal: true

require 'tmpdir'
require 'yaml'
require_relative '../../lib/compiler/config_loader'
require_relative '../../lib/catalog/provider_resolver'
require_relative '../../lib/compiler/schema_validator'

Dir.mktmpdir('socgen_config_pipeline') do |root|
  base = File.join(root, 'base.yaml')
  child = File.join(root, 'child.yaml')
  File.write(base, YAML.dump(
    'schema' => 1, 'name' => 'base', 'backend' => 'typed_fabric',
    'fabric' => { 'data_width' => 64 }, 'masters' => [], 'targets' => {},
    'regions' => [], 'software' => {}, 'features' => { 'qos' => { 'enabled' => false } },
    'platform' => { 'type' => 'xilinx', 'board' => 'test_board' }
  ))
  File.write(child, YAML.dump(
    'base_config' => 'base.yaml', 'name' => 'child',
    'features' => { 'qos' => { 'enabled' => true } },
    'provider_modes' => %w[simulation synthesis]
  ))
  loaded, sources = SocgenConfigLoader.load(child, root: root)
  abort 'config inheritance source closure mismatch' unless sources == [base, child]
  abort 'config deep merge mismatch' unless loaded.dig('features', 'qos', 'enabled') == true
  abort 'config inherited field missing' unless loaded.dig('fabric', 'data_width') == 64
  abort 'config inherited platform missing' unless loaded.dig('platform', 'board') == 'test_board'
  top = SocgenSchemaValidator.validate_top_level(loaded)
  abort 'schema validation mismatch' unless top == { schema: 1, name: 'child', backend: 'typed_fabric' }
  abort 'provider mode resolution mismatch' unless SocgenProviderResolver.modes(loaded) == %w[simulation synthesis]

  platform_free = File.join(root, 'platform_free.yaml')
  File.write(platform_free, YAML.dump(
    'base_config' => 'base.yaml', 'name' => 'platform_free', 'platform' => nil
  ))
  platform_free_loaded, = SocgenConfigLoader.load(platform_free, root: root)
  abort 'platform null did not override inherited platform' unless platform_free_loaded['platform'].nil?

  cycle_a = File.join(root, 'cycle_a.yaml')
  cycle_b = File.join(root, 'cycle_b.yaml')
  File.write(cycle_a, YAML.dump('base_config' => 'cycle_b.yaml'))
  File.write(cycle_b, YAML.dump('base_config' => 'cycle_a.yaml'))
  begin
    SocgenConfigLoader.load(cycle_a, root: root)
    abort 'configuration cycle unexpectedly passed'
  rescue SocgenDiagnostics::Error => error
    abort 'configuration cycle error code mismatch' unless error.code == 'SOCGEN-E102'
  end

  begin
    SocgenProviderResolver.modes('provider_modes' => %w[simulation simulation])
    abort 'duplicate provider mode unexpectedly passed'
  rescue SocgenDiagnostics::Error => error
    abort 'provider error code mismatch' unless error.code == 'SOCGEN-E310'
  end
end

puts 'SOCGEN_CONFIG_PIPELINE_PASS inheritance=1 schema=1 provider=1 negatives=2'
