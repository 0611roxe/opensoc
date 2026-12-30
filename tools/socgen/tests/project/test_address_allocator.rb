#!/usr/bin/env ruby
# frozen_string_literal: true

require_relative '../../lib/project/address_allocator'

POOLS = {
  'memory' => { 'start' => 0x0000, 'end' => 0x8000, 'alignment' => 0x1000 },
  'peripheral' => { 'start' => 0x1_0000, 'end' => 0x1_8000, 'alignment' => 0x1000 }
}.freeze

def allocate(windows, pools: POOLS, lock: {}, reserved: [], width: 20)
  SocgenAddressAllocator.allocate(pools: pools, windows: windows, address_width: width,
                                  lock: lock, reserved: reserved)
end

def bases(result)
  result.fetch('windows').to_h { |entry| [entry.fetch('name'), entry.fetch('base')] }
end

def expect_error(label, text = nil)
  yield
  abort "#{label} unexpectedly passed"
rescue SocgenDiagnostics::Error => error
  abort "#{label} error code mismatch: #{error.formatted}" unless error.code == 'SOCGEN-E420'
  abort "#{label} missing #{text.inspect}: #{error.formatted}" if text && !error.formatted.include?(text)
end

mixed = [
  { 'name' => 'fixed', 'pool' => 'peripheral', 'type' => 'uart', 'size' => '4KiB',
    'address' => 'fixed:0x12000' },
  { 'name' => 'preferred_ok', 'pool' => 'peripheral', 'type' => 'uart', 'size' => 0x1000,
    'address' => 'preferred:0x14000' },
  { 'name' => 'preferred_move', 'pool' => 'peripheral', 'type' => 'uart', 'size' => 0x1000,
    'address' => 'preferred:0x12000' },
  { 'name' => 'locked', 'pool' => 'peripheral', 'island' => 'apb', 'type' => 'plic', 'size' => 0x1000,
    'address' => 'locked_auto' },
  { 'name' => 'auto', 'pool' => 'peripheral', 'island' => 'apb', 'type' => 'clint', 'size' => 0x1000,
    'address' => 'auto' }
]
result = allocate(mixed.reverse)
expected = { 'fixed' => 0x12000, 'preferred_move' => 0x10000, 'preferred_ok' => 0x14000,
             'auto' => 0x11000, 'locked' => 0x13000 }
abort "mixed allocation mismatch: #{bases(result).inspect}" unless bases(result) == expected
abort 'preferred relocation was not reported' unless result.fetch('changes') == [{
  'name' => 'preferred_move', 'kind' => 'preferred_relocated',
  'requested_base' => 0x12000, 'allocated_base' => 0x10000
}]
abort 'locked_auto missing from lock' unless result.dig('lock', 'addresses', 'locked', 'base') == 0x13000
abort 'plain auto must not become address ABI lock' if result.dig('lock', 'addresses').key?('auto')

permuted = allocate(mixed.rotate(2))
abort 'input ordering changed allocation' unless bases(permuted) == bases(result)

lock = result.fetch('lock')
expanded = mixed + [{ 'name' => 'aaa_new', 'pool' => 'peripheral', 'island' => 'a', 'type' => 'a',
                      'size' => 0x1000, 'address' => 'locked_auto' }]
locked_again = allocate(expanded, lock: lock)
abort 'new stable-sort predecessor moved locked window' unless bases(locked_again)['locked'] == 0x13000

stale_lock = allocate([{ 'name' => 'old', 'pool' => 'peripheral', 'size' => 0x1000,
                         'address' => 'locked_auto' }]).fetch('lock')
after_delete = allocate([{ 'name' => 'new', 'pool' => 'peripheral', 'size' => 0x1000,
                           'address' => 'locked_auto' }], lock: stale_lock)
abort 'deleted locked window hole was reused' unless bases(after_delete)['new'] == 0x11000
abort 'deleted locked window was not retained' unless after_delete.dig('lock', 'addresses', 'old', 'base') == 0x10000

reserved = allocate([{ 'name' => 'auto', 'pool' => 'memory', 'size' => 0x1000, 'address' => 'auto' }],
                    reserved: [{ 'name' => 'boot', 'base' => 0, 'size' => 0x1000 }])
abort 'reserved boot window was not skipped' unless bases(reserved)['auto'] == 0x1000

exact = allocate([{ 'name' => 'fill', 'pool' => 'memory', 'size' => 0x8000, 'address' => 'auto' }])
abort 'exact pool fill failed' unless bases(exact)['fill'].zero?

natural = allocate([{ 'name' => 'aligned', 'pool' => 'memory', 'size' => 0x1000,
                      'alignment' => 0x2000, 'address' => 'auto' }],
                   reserved: [{ 'base' => 0, 'size' => 0x1000 }])
abort 'IP alignment was not applied' unless bases(natural)['aligned'] == 0x2000

expect_error('fixed overlap', 'address overlap') do
  allocate([
    { 'name' => 'a', 'pool' => 'memory', 'size' => 0x2000, 'address' => 'fixed:0x0' },
    { 'name' => 'b', 'pool' => 'memory', 'size' => 0x1000, 'address' => 'fixed:0x1000' }
  ])
end
expect_error('unaligned fixed', 'not aligned') do
  allocate([{ 'name' => 'bad', 'pool' => 'memory', 'size' => 0x1000, 'address' => 'fixed:0x1' }])
end
expect_error('one byte pool overflow', 'outside pool') do
  allocate([{ 'name' => 'bad', 'pool' => 'memory', 'size' => 0x1001,
              'address' => 'fixed:0x7000' }])
end
expect_error('fabric overflow', 'fabric address width') do
  small_pool = { 'top' => { 'start' => 0xf000, 'end' => 0x1_0001, 'alignment' => 1 } }
  allocate([{ 'name' => 'bad', 'pool' => 'top', 'size' => 1, 'address' => 'fixed:0x10000' }],
           pools: small_pool, width: 16)
end
expect_error('pool exhaustion', 'exhausted') do
  allocate([
    { 'name' => 'a', 'pool' => 'memory', 'size' => 0x8000, 'address' => 'auto' },
    { 'name' => 'b', 'pool' => 'memory', 'size' => 1, 'address' => 'auto' }
  ])
end
expect_error('lock conflict', 'address overlap') do
  allocate([{ 'name' => 'new_fixed', 'pool' => 'peripheral', 'size' => 0x1000,
              'address' => 'fixed:0x10000' }], lock: stale_lock)
end
expect_error('lock contract change', 'size changed') do
  allocate([{ 'name' => 'old', 'pool' => 'peripheral', 'size' => 0x2000,
              'address' => 'locked_auto' }], lock: stale_lock)
end
expect_error('lock alignment corruption', 'not aligned') do
  corrupted = Marshal.load(Marshal.dump(stale_lock))
  corrupted['addresses']['old']['base'] = 0x10001
  allocate([{ 'name' => 'old', 'pool' => 'peripheral', 'size' => 0x1000,
              'address' => 'locked_auto' }], lock: corrupted)
end
expect_error('minimum size', 'below minimum') do
  allocate([{ 'name' => 'bad', 'pool' => 'memory', 'size' => 0x1000, 'min_size' => 0x2000,
              'address' => 'auto' }])
end
expect_error('implemented capacity', 'implemented size exceeds') do
  allocate([{ 'name' => 'bad', 'pool' => 'memory', 'size' => 0x1000, 'implemented_size' => 0x1001,
              'address' => 'auto' }])
end
expect_error('missing required field', 'missing size') do
  allocate([{ 'name' => 'bad', 'pool' => 'memory', 'address' => 'auto' }])
end
expect_error('lock alignment contract change', 'alignment changed') do
  aligned_lock = allocate([{ 'name' => 'old', 'pool' => 'memory', 'size' => 0x1000,
                             'alignment' => 0x1000, 'address' => 'locked_auto' }]).fetch('lock')
  allocate([{ 'name' => 'old', 'pool' => 'memory', 'size' => 0x1000,
              'alignment' => 0x2000, 'address' => 'locked_auto' }], lock: aligned_lock)
end

alias_api = AddressAllocator.allocate(pools: POOLS, requests: [
  { 'name' => 'alias', 'pool' => 'memory', 'size' => 0x1000, 'mode' => 'locked_auto' }
], address_width: 20, previous_lock: {})
abort 'requests/previous_lock API or start alias failed' unless alias_api.dig('allocations', 'alias', 'start') == 0
start_only_lock = Marshal.load(Marshal.dump(alias_api.fetch('lock')))
start_only_lock['addresses']['alias'].delete('base')
start_restored = AddressAllocator.allocate(pools: POOLS, requests: [
  { 'name' => 'alias', 'pool' => 'memory', 'size' => 0x1000, 'mode' => 'locked_auto' }
], address_width: 20, previous_lock: start_only_lock)
abort 'start-only lock recovery failed' unless start_restored.dig('allocations', 'alias', 'base') == 0

puts 'SOCGEN_ADDRESS_ALLOCATOR_PASS modes=4 stable=1 lock=1 stale=1 boundaries=5 negatives=12 alias_api=1'
