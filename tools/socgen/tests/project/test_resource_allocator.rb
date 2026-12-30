#!/usr/bin/env ruby
# frozen_string_literal: true

require_relative '../../lib/project/resource_allocator'

implicit = [{ 'name' => 'zeta' }, { 'name' => 'alpha' }]
ordered = SocgenResourceAllocator.array(implicit, label: 'masters')
abort 'implicit stable-name allocation failed' unless ordered.map { |entry| [entry['name'], entry['index']] } == [['alpha', 0], ['zeta', 1]]

explicit = [{ 'name' => 'zeta', 'index' => 0 }, { 'name' => 'alpha', 'index' => 1 }]
ordered = SocgenResourceAllocator.array(explicit.reverse, label: 'masters')
abort 'explicit allocation failed' unless ordered.map { |entry| entry['name'] } == %w[zeta alpha]

targets = {
  'slow' => { 'index' => 1, 'protocol' => 'apb4' },
  'memory' => { 'index' => 0, 'protocol' => 'axi4' }
}
ordered_targets = SocgenResourceAllocator.map(targets, label: 'targets')
abort 'map allocation failed' unless ordered_targets.keys == %w[memory slow]

begin
  SocgenResourceAllocator.array([{ 'name' => 'a', 'index' => 1 }], label: 'masters')
  abort 'non-contiguous index unexpectedly passed'
rescue SocgenDiagnostics::Error => error
  abort 'allocator error code mismatch' unless error.code == 'SOCGEN-E410'
end

puts 'SOCGEN_RESOURCE_ALLOCATOR_PASS implicit=1 explicit=1 map=1 negative=1'
