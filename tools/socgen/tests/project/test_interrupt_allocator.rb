#!/usr/bin/env ruby
# frozen_string_literal: true

require_relative '../../lib/project/interrupt_allocator'

def allocate(interrupts, max_source: 8, lock: {})
  SocgenInterruptAllocator.allocate(interrupts: interrupts, max_source: max_source, lock: lock)
end

def sources(result)
  result.fetch('interrupts').to_h { |entry| [entry.fetch('allocation_key'), entry.fetch('source')] }
end

def expect_error(label, text = nil)
  yield
  abort "#{label} unexpectedly passed"
rescue SocgenDiagnostics::Error => error
  abort "#{label} error code mismatch: #{error.formatted}" unless error.code == 'SOCGEN-E421'
  abort "#{label} missing #{text.inspect}: #{error.formatted}" if text && !error.formatted.include?(text)
end

entries = [
  { 'name' => 'uart', 'type' => 'uart', 'irq' => 'fixed:3' },
  { 'name' => 'gpio', 'type' => 'gpio', 'irq' => 'auto' },
  { 'name' => 'timer', 'type' => 'timer', 'irq' => 'locked_auto' },
  { 'name' => 'dma', 'type' => 'dma', 'irq_index' => 1, 'irq' => 'auto' },
  { 'name' => 'dma', 'type' => 'dma', 'irq_index' => 0, 'irq' => 'auto' }
]
result = allocate(entries.reverse)
expected = { 'dma' => 1, 'dma:1' => 2, 'gpio' => 4, 'timer' => 5, 'uart' => 3 }
abort "IRQ allocation mismatch: #{sources(result).inspect}" unless sources(result) == expected
abort 'source 0 was allocated' if sources(result).value?(0)
abort 'auto IRQ was not persisted in lock' unless result.dig('lock', 'interrupts', 'gpio', 'source') == 4
abort 'fixed IRQ must not be persisted in allocation lock' if result.dig('lock', 'interrupts').key?('uart')

permuted = allocate(entries.rotate(3))
abort 'IRQ input ordering changed allocation' unless sources(permuted) == sources(result)

expanded = entries + [{ 'name' => 'aaa', 'type' => 'aaa', 'irq' => 'auto' }]
locked_again = allocate(expanded, lock: result.fetch('lock'))
expected.each do |key, source|
  abort "adding IRQ moved #{key}" unless sources(locked_again)[key] == source
end
abort 'new IRQ did not use the lowest remaining source' unless sources(locked_again)['aaa'] == 6

stale_lock = allocate([{ 'name' => 'old', 'irq' => 'auto' }], max_source: 3).fetch('lock')
after_delete = allocate([{ 'name' => 'new', 'irq' => 'auto' }], max_source: 3, lock: stale_lock)
abort 'deleted IRQ source was reused' unless sources(after_delete)['new'] == 2
abort 'deleted IRQ lock was not retained' unless after_delete.dig('lock', 'interrupts', 'old', 'source') == 1

count_form = SocgenInterruptAllocator.allocate(interrupts: [{ 'name' => 'one' }], source_count: 2)
abort 'source_count form failed' unless sources(count_form)['one'] == 1

expect_error('reserved source zero', 'reserved PLIC source 0') do
  allocate([{ 'name' => 'bad', 'irq' => 'fixed:0' }])
end
expect_error('fixed conflict', 'source 2 conflict') do
  allocate([{ 'name' => 'a', 'irq' => 'fixed:2' }, { 'name' => 'b', 'irq' => 'fixed:2' }])
end
expect_error('source overflow', 'outside 1..8') do
  allocate([{ 'name' => 'bad', 'irq' => 'fixed:9' }])
end
expect_error('source exhaustion', 'exhausted') do
  allocate([{ 'name' => 'a' }, { 'name' => 'b' }], max_source: 1)
end
expect_error('lock conflict', 'source 1 conflict') do
  allocate([{ 'name' => 'fixed', 'irq' => 'fixed:1' }], max_source: 3, lock: stale_lock)
end
expect_error('duplicate multi-IRQ key', 'allocation keys must be unique') do
  allocate([{ 'name' => 'same', 'irq_index' => 1 }, { 'name' => 'same', 'irq_index' => 1 }])
end
expect_error('bad source count', 'at least one usable') do
  SocgenInterruptAllocator.allocate(interrupts: [], source_count: 1)
end
expect_error('ambiguous source limit', 'not both') do
  SocgenInterruptAllocator.allocate(interrupts: [], source_count: 4, max_source: 3)
end

alias_api = InterruptAllocator.allocate(requests: [{ 'name' => 'alias' }], max_source: 1, previous_lock: {})
abort 'requests/previous_lock IRQ API failed' unless alias_api.dig('allocations', 'alias', 'source') == 1

puts 'SOCGEN_INTERRUPT_ALLOCATOR_PASS fixed=1 auto=1 lock=1 multi_irq=1 stable=1 negatives=8 alias_api=1'
