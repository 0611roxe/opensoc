#!/usr/bin/env ruby
# frozen_string_literal: true

require_relative '../../lib/contracts/connection_graph'
require_relative '../../lib/providers/targets/fragment'
require_relative '../../lib/providers/masters/fragment'

def expect_graph(label, contains)
  yield
  abort "#{label} unexpectedly passed"
rescue SocgenConnectionGraph::Error => error
  abort "#{label} diagnostic mismatch: #{error.message}" unless error.message.include?(contains)
end

def provider(name, type, bus:, interrupts: [], initiators: [], sidebands: [], external_ports: [])
  SocgenProviders::Fragment.new(
    fragment_abi: 2, adapter: "#{type}", adapter_abi: 1,
    instance_name: name, provider_type: type, provider_variant: "#{type}_rtl",
    bus_endpoints: [bus], interrupt_outputs: interrupts,
    initiator_endpoints: initiators, sideband_endpoints: sidebands,
    external_ports: external_ports
  )
end

def master(bus)
  SocgenMasterProviders::Fragment.new(
    fragment_abi: 2, adapter: 'core', adapter_abi: 1,
    instance_name: 'core', provider_type: 'core', provider_variant: 'core_rtl',
    top_suffix: 'design_top', master_signal: 'master_core', bus_endpoints: [bus]
  )
end

axi = {
  'protocol' => 'axi4', 'address_width' => 32, 'data_width' => 32,
  'id_width' => 5, 'user_width' => 1, 'clock_domain' => 'fabric'
}
apb = { 'protocol' => 'apb4', 'address_width' => 32, 'data_width' => 32,
        'id_width' => 0, 'clock_domain' => 'apb' }
ir = {
  'masters' => [{ 'name' => 'core', 'endpoint' => axi }],
  'targets' => [
    { 'name' => 'clint', 'endpoint' => axi },
    { 'name' => 'apb_sys', 'endpoint' => apb }
  ],
  'interrupts' => [{ 'name' => 'uart0_irq', 'owner' => 'uart0', 'source' => 1 }]
}
instances = [
  { 'name' => 'clint', 'target' => 'clint' },
  { 'name' => 'plic', 'target' => 'apb_sys', 'local_index' => 0 },
  { 'name' => 'uart0', 'target' => 'apb_sys', 'local_index' => 1 }
]
clint_bus = { 'name' => 'clint.bus', 'direction' => 'target', 'signal' => 'provider_clint',
              'target' => 'clint', 'required' => true, **axi }
plic_bus = { 'name' => 'plic.bus', 'direction' => 'target', 'signal' => 'provider_apb_sys[0]',
             'target' => 'apb_sys', 'local_index' => 0, 'required' => true, **apb }
uart_bus = { 'name' => 'uart0.bus', 'direction' => 'target', 'signal' => 'provider_apb_sys[1]',
             'target' => 'apb_sys', 'local_index' => 1, 'required' => true, **apb }
timer_irq = { 'name' => 'clint.timer', 'role' => 'cpu_local', 'cpu_role' => 'timer',
              'signal' => 'timer_irq_o', 'width' => 1 }
software_irq = { 'name' => 'clint.software', 'role' => 'cpu_local', 'cpu_role' => 'software',
                 'signal' => 'software_irq_o', 'width' => 1 }
external_irq = { 'name' => 'plic.external', 'role' => 'cpu_target', 'cpu_role' => 'external',
                 'signal' => 'external_irq_o', 'width' => 1 }
uart_irq = { 'name' => 'uart0.irq', 'role' => 'plic_source', 'signal' => 'irq_uart0',
             'sources' => [1], 'source_domain' => 'apb' }
fragments = [
  provider('clint', 'clint', bus: clint_bus, interrupts: [timer_irq, software_irq]),
  provider('plic', 'plic', bus: plic_bus, interrupts: [external_irq]),
  provider('uart0', 'uart', bus: uart_bus, interrupts: [uart_irq])
]
core_bus = { 'name' => 'core.bus', 'direction' => 'external_initiator',
             'signal' => 'master_core', 'required' => true, **axi }
master_fragment = master(core_bus)

graph = SocgenConnectionGraph.build(
  ir: ir, instances: instances, fragments: fragments, master_fragment: master_fragment
)
abort 'connection graph bus count mismatch' unless graph.fetch('bus_connections').length == 3
abort 'connection graph IRQ count mismatch' unless graph.fetch('interrupt_connections').length == 4
abort 'connection graph hash is malformed' unless graph.fetch('sha256').match?(/\A[0-9a-f]{64}\z/)
abort 'connection graph is not deeply frozen' unless graph.frozen? && graph.fetch('bus_connections').frozen?

negative_count = 0
negative = lambda do |label, contains, &block|
  negative_count += 1
  expect_graph(label, contains, &block)
end
build = lambda do |test_ir: ir, test_instances: instances, test_fragments: fragments,
                   test_master: master_fragment, links: []|
  SocgenConnectionGraph.build(
    ir: test_ir, instances: test_instances, fragments: test_fragments,
    master_fragment: test_master, sideband_links: links
  )
end

negative.call('instance set', 'instance set') { build.call(test_instances: instances.drop(1)) }
negative.call('duplicate fragment', 'duplicate provider fragment') { build.call(test_fragments: fragments + [fragments.last]) }
negative.call('missing provider bus', 'exactly one target bus') do
  build.call(test_fragments: fragments[0, 2] + [provider('uart0', 'uart', bus: uart_bus, interrupts: [uart_irq]).then do |fragment|
    SocgenProviders::Fragment.new(**fragment.to_h.transform_keys(&:to_sym).merge(bus_endpoints: []))
  end])
end
negative.call('bus direction', 'direction must be target') do
  changed = provider('uart0', 'uart', bus: uart_bus.merge('direction' => 'external_target'), interrupts: [uart_irq])
  build.call(test_fragments: fragments[0, 2] + [changed])
end
negative.call('bus target', 'bus target mismatch') do
  changed = provider('uart0', 'uart', bus: uart_bus.merge('target' => 'clint'), interrupts: [uart_irq])
  build.call(test_fragments: fragments[0, 2] + [changed])
end
negative.call('unknown target', 'unknown target') do
  changed_instance = instances.last.merge('target' => 'missing')
  changed = provider('uart0', 'uart', bus: uart_bus.merge('target' => 'missing'), interrupts: [uart_irq])
  build.call(test_instances: instances[0, 2] + [changed_instance], test_fragments: fragments[0, 2] + [changed])
end
negative.call('target protocol', 'protocol mismatch') do
  changed = provider('uart0', 'uart', bus: uart_bus.merge('protocol' => 'apb3'), interrupts: [uart_irq])
  build.call(test_fragments: fragments[0, 2] + [changed])
end
negative.call('local index', 'local index mismatch') do
  changed = provider('uart0', 'uart', bus: uart_bus.merge('local_index' => 2), interrupts: [uart_irq])
  build.call(test_fragments: fragments[0, 2] + [changed])
end
negative.call('duplicate bus signal', 'multiple instances') do
  changed = provider('uart0', 'uart', bus: uart_bus.merge('signal' => plic_bus.fetch('signal')), interrupts: [uart_irq])
  build.call(test_fragments: fragments[0, 2] + [changed])
end
ir_with_dma = Marshal.load(Marshal.dump(ir))
ir_with_dma['masters'] << { 'name' => 'dma0', 'endpoint' => { 'protocol' => 'ahb_lite', 'data_width' => 32,
                                                               'id_width' => 0, 'clock_domain' => 'ahb' } }
negative.call('initiator set', 'initiator master set') { build.call(test_ir: ir_with_dma) }
dma_endpoint = { 'name' => 'dma0', 'protocol' => 'axi4', 'clock_domain' => 'ahb' }
changed_uart = provider('uart0', 'uart', bus: uart_bus, interrupts: [uart_irq], initiators: [dma_endpoint])
negative.call('initiator protocol', 'protocol mismatch') do
  build.call(test_ir: ir_with_dma, test_fragments: fragments[0, 2] + [changed_uart])
end
negative.call('master identity', 'identity must match core') do
  changed = SocgenMasterProviders::Fragment.new(
    fragment_abi: 2, adapter: 'core', adapter_abi: 1, instance_name: 'cpu0',
    provider_type: 'core', provider_variant: 'core_rtl', top_suffix: 'design_top',
    master_signal: 'master_core', bus_endpoints: [core_bus]
  )
  build.call(test_master: changed)
end
negative.call('master endpoint count', 'exactly one bus') do
  changed = SocgenMasterProviders::Fragment.new(
    fragment_abi: 2, adapter: 'core', adapter_abi: 1, instance_name: 'core',
    provider_type: 'core', provider_variant: 'core_rtl', top_suffix: 'design_top',
    master_signal: 'master_core'
  )
  build.call(test_master: changed)
end
negative.call('master direction', 'direction must be initiator') do
  build.call(test_master: master(core_bus.merge('direction' => 'target')))
end
negative.call('master signal', 'master_signal') do
  build.call(test_master: master(core_bus.merge('signal' => 'wrong_master')))
end
negative.call('master width', 'data_width mismatch') do
  build.call(test_master: master(core_bus.merge('data_width' => 64)))
end
duplicate_irq_plic = provider('plic', 'plic', bus: plic_bus, interrupts: [external_irq, uart_irq])
negative.call('duplicate IRQ name', 'duplicate names') do
  build.call(test_fragments: [fragments.first, duplicate_irq_plic, fragments.last])
end
second_source = uart_irq.merge('name' => 'plic.source_copy')
duplicate_source_plic = provider('plic', 'plic', bus: plic_bus, interrupts: [external_irq, second_source])
negative.call('duplicate IRQ source', 'duplicate source IDs') do
  build.call(test_fragments: [fragments.first, duplicate_source_plic, fragments.last])
end
negative.call('resolved IRQ set', 'does not match resolved') do
  build.call(test_ir: ir.merge('interrupts' => [{ 'name' => 'other', 'owner' => 'uart0', 'source' => 2 }]))
end
plic_without_external = provider('plic', 'plic', bus: plic_bus)
negative.call('missing CPU IRQ role', 'external CPU interrupt') do
  build.call(test_fragments: [fragments.first, plic_without_external, fragments.last])
end
extra_external = provider('uart0', 'uart', bus: uart_bus, interrupts: [uart_irq, external_irq.merge('name' => 'uart0.external')])
negative.call('duplicate CPU IRQ role', 'external CPU interrupt') do
  build.call(test_fragments: fragments[0, 2] + [extra_external])
end

source = { 'name' => 'uart0.req', 'kind' => 'dma_request', 'direction' => 'source',
           'request' => 'uart_req', 'ack' => 'uart_ack', 'clock_domain' => 'apb', 'required' => true }
sink = { 'name' => 'plic.sink', 'kind' => 'dma_request', 'direction' => 'sink',
         'request' => 'plic_req', 'ack' => 'plic_ack', 'clock_domain' => 'apb', 'required' => false }
side_uart = provider('uart0', 'uart', bus: uart_bus, interrupts: [uart_irq], sidebands: [source])
side_plic = provider('plic', 'plic', bus: plic_bus, interrupts: [external_irq], sidebands: [sink])
negative.call('required sideband', 'is not connected') do
  build.call(test_fragments: [fragments.first, side_plic, side_uart])
end
negative.call('missing sideband source', 'does not exist') do
  build.call(test_fragments: [fragments.first, side_plic, side_uart],
             links: [{ 'kind' => 'dma_request', 'from' => 'missing.req', 'to' => 'plic.sink' }])
end
negative.call('sideband kind', 'kind mismatch') do
  build.call(test_fragments: [fragments.first, side_plic, side_uart],
             links: [{ 'kind' => 'other', 'from' => 'uart0.req', 'to' => 'plic.sink' }])
end

conflict_plic = provider('plic', 'plic', bus: plic_bus, interrupts: [external_irq],
                         external_ports: [{ 'name' => 'shared_pin', 'direction' => 'input', 'width' => 1 }])
conflict_uart = provider('uart0', 'uart', bus: uart_bus, interrupts: [uart_irq],
                         external_ports: [{ 'name' => 'shared_pin', 'direction' => 'output', 'width' => 1 }])
negative.call('external port conflict', 'conflicting contracts') do
  build.call(test_fragments: [fragments.first, conflict_plic, conflict_uart])
end

puts "SOCGEN_CONNECTION_GRAPH_PASS providers=3 buses=3 irqs=4 hash=1 frozen=1 negatives=#{negative_count}"
