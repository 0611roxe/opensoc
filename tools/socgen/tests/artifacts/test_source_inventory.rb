#!/usr/bin/env ruby
# frozen_string_literal: true

require 'fileutils'
require 'tmpdir'
require_relative '../../lib/artifacts/source_inventory'

Dir.mktmpdir('socgen_source_inventory_') do |root|
  %w[a b c d e f g h i j k l].each do |name|
    File.write(File.join(root, name), "#{name}\n")
  end
  override = File.join(root, 'override')
  File.write(override, "override\n")
  manifest = { path: 'c', sources: %w[d a], profile_dependencies: ['e'] }
  master = {
    'sources' => { 'simulation' => %w[f a], 'synthesis' => ['g'] },
    'dependencies' => ['h']
  }
  arguments = {
    root: root, software_paths: %w[a b], integration_sources: %w[b c], config_sources: ['d'],
    ip_manifests: [manifest], master_implementations: [master],
    provider_modes: %w[simulation synthesis], configuration_inputs: ['i'],
    generator_components: %w[j a], reference_map: 'k', adapter_catalog: 'l',
    source_overrides: { 'i' => override }, extra_sources: %w[a]
  }
  first = SocgenSourceInventory.build(**arguments)
  second = SocgenSourceInventory.build(**arguments)
  expected = %w[a b c d e f g h k l i j]
  abort 'source inventory order or deduplication mismatch' unless first.fetch('paths') == expected
  abort 'source inventory is nondeterministic' unless first == second
  abort 'source override digest was not used' unless
    first.dig('digests', 'i') == Digest::SHA256.file(override).hexdigest
  begin
    first.fetch('paths') << 'mutation'
    abort 'source inventory paths are mutable'
  rescue FrozenError
    nil
  end
  begin
    SocgenSourceInventory.build(**arguments.merge(extra_sources: ['missing']))
    abort 'missing source unexpectedly passed'
  rescue SocgenDiagnostics::Error => error
    abort 'missing source diagnostic mismatch' unless error.code == 'SOCGEN-E701'
  end
  begin
    SocgenSourceInventory.build(**arguments.merge(extra_sources: ['../escape']))
    abort 'escaping source unexpectedly passed'
  rescue SocgenDiagnostics::Error => error
    abort 'escaping source diagnostic mismatch' unless error.code == 'SOCGEN-E701'
  end
end

puts 'SOCGEN_SOURCE_INVENTORY_PASS order=12 deterministic=1 override=1 frozen=2 negatives=2'
