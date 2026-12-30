#!/usr/bin/env ruby
# frozen_string_literal: true

require_relative '../../lib/providers/targets/registry'

class FakeAdapter
  def validate(instance, _context)
    raise 'missing instance name' unless instance['name']
  end

  def emit(instance, _context)
    SocgenProviders::Fragment.new(instances: ["i_#{instance.fetch('name')}"])
  end
end

def expect_error(label, contains)
  yield
  abort "#{label} unexpectedly passed"
rescue SocgenDiagnostics::Error => error
  abort "#{label} used wrong diagnostic #{error.code}" unless error.code == 'SOCGEN-E422'
  abort "#{label} missing text #{contains}" unless error.message.include?(contains)
end

registry = SocgenProviders::Registry.new
registry.register('fake', abi: 1, adapter: FakeAdapter.new)
fragment = registry.emit(
  { 'adapter' => 'fake', 'abi' => 1 }, { 'name' => 'uart0', 'type' => 'fake' }, {}
)
abort 'fragment payload changed' unless fragment.instances == ['i_uart0']
abort 'fragment is mutable' unless fragment.frozen? && fragment.instances.frozen?
expect_error('duplicate ABI', 'duplicate provider adapter') do
  registry.register('fake', abi: 1, adapter: FakeAdapter.new)
end
expect_error('unknown adapter', 'unknown provider adapter') do
  registry.fetch('missing', abi: 1)
end
expect_error('missing ABI', 'binding is missing') do
  registry.emit({ 'adapter' => 'fake' }, { 'name' => 'uart0', 'type' => 'fake' }, {})
end
expect_error('invalid implementation', 'respond to validate and emit') do
  registry.register('bad', abi: 1, adapter: Object.new)
end
begin
  SocgenProviders::Fragment.new(declarations: 'not-an-array')
  abort 'invalid fragment unexpectedly passed'
rescue ArgumentError => error
  abort 'invalid fragment diagnostic changed' unless error.message.include?('must be an array')
end

puts 'SOCGEN_PROVIDER_REGISTRY_PASS adapters=1 fragments=1 negatives=5 frozen=1'
