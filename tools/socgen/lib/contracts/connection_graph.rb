# frozen_string_literal: true

require_relative 'fragment_contract'

# Builds a fail-closed, immutable connection contract from resolved IR and
# instance adapter fragments. It does not emit RTL and contains no IP type
# knowledge.
module SocgenConnectionGraph
  class Error < StandardError; end

  module_function

  def build(ir:, instances:, fragments:, master_fragment: nil, sideband_links: [])
    provider_fragments = index_fragments(fragments, 'provider')
    instance_names = instances.map { |instance| instance.fetch('name') }.sort
    fail_graph('provider fragment instance set does not match resolved instances') unless
      provider_fragments.keys.sort == instance_names

    targets = ir.fetch('targets').to_h { |target| [target.fetch('name'), target] }
    masters = ir.fetch('masters').to_h { |master| [master.fetch('name'), master] }
    buses = validate_provider_buses(instances, provider_fragments, targets)
    initiators = validate_initiators(provider_fragments, masters)
    master_bus = validate_master(master_fragment, masters.fetch('core')) if master_fragment
    interrupts = validate_interrupts(provider_fragments, ir.fetch('interrupts'))
    sidebands = validate_sidebands(provider_fragments, sideband_links)
    external_ports = validate_external_ports(provider_fragments, master_fragment)
    graph = {
      'schema' => 1,
      'provider_fragments' => provider_fragments.transform_values(&:fingerprint),
      'master_fragment' => master_fragment&.fingerprint,
      'bus_connections' => buses,
      'initiator_connections' => initiators,
      'master_connection' => master_bus,
      'interrupt_connections' => interrupts,
      'sideband_connections' => sidebands,
      'external_ports' => external_ports
    }
    graph['sha256'] = SocgenFragmentContract.fingerprint(graph)
    SocgenFragmentContract.deep_freeze(graph)
  rescue KeyError => error
    fail_graph("connection graph is missing #{error.key}")
  end

  def index_fragments(fragments, label)
    result = {}
    fragments.each do |fragment|
      contract = fragment.to_h
      name = contract.fetch('instance_name')
      fail_graph("duplicate #{label} fragment instance #{name}") if result.key?(name)
      result[name] = fragment
    end
    result
  end

  def validate_provider_buses(instances, fragments, targets)
    signals = {}
    instances.sort_by { |instance| instance.fetch('name') }.flat_map do |instance|
      name = instance.fetch('name')
      endpoints = fragments.fetch(name).bus_endpoints
      fail_graph("provider fragment #{name} must expose exactly one target bus endpoint") unless endpoints.length == 1
      endpoint = endpoints.fetch(0)
      fail_graph("provider fragment #{name} bus direction must be target") unless endpoint.fetch('direction') == 'target'
      target_name = instance.fetch('target')
      fail_graph("provider fragment #{name} bus target mismatch") unless endpoint.fetch('target') == target_name
      target = targets[target_name]
      fail_graph("provider fragment #{name} references unknown target #{target_name}") unless target
      compare_endpoint!("provider #{name}", endpoint, target.fetch('endpoint'))
      if instance.key?('local_index') && endpoint['local_index'] != instance.fetch('local_index')
        fail_graph("provider fragment #{name} local index mismatch")
      end
      signal = endpoint.fetch('signal')
      fail_graph("provider bus signal #{signal} is driven by multiple instances") if signals.key?(signal)
      signals[signal] = name
      [{
        'instance' => name, 'endpoint' => endpoint.fetch('name'), 'target' => target_name,
        'local_index' => endpoint['local_index'], 'signal' => signal,
        'protocol' => endpoint.fetch('protocol'), 'required' => endpoint.fetch('required', true)
      }.compact]
    end
  end

  def validate_initiators(fragments, masters)
    endpoints = fragments.values.flat_map(&:initiator_endpoints)
    names = endpoints.map { |endpoint| endpoint.fetch('name') }
    fail_graph('provider initiator endpoints contain duplicate names') unless names.uniq.length == names.length
    expected = masters.keys.reject { |name| name == 'core' }.sort
    fail_graph('provider initiator master set does not match resolved masters') unless names.sort == expected
    endpoints.sort_by { |endpoint| endpoint.fetch('name') }.map do |endpoint|
      name = endpoint.fetch('name')
      compare_endpoint!("initiator #{name}", endpoint, masters.fetch(name).fetch('endpoint'))
      {
        'master' => name, 'endpoint' => endpoint.fetch('name'),
        'signal' => endpoint.fetch('signal', "master_#{name}"),
        'protocol' => endpoint.fetch('protocol'), 'required' => endpoint.fetch('required', true)
      }
    end
  end

  def validate_master(fragment, core)
    contract = fragment.to_h
    fail_graph('master fragment identity must match core') unless contract.fetch('instance_name') == 'core'
    endpoints = fragment.bus_endpoints
    fail_graph('master fragment must expose exactly one bus endpoint') unless endpoints.length == 1
    endpoint = endpoints.fetch(0)
    fail_graph('master fragment bus direction must be initiator') unless
      %w[initiator external_initiator].include?(endpoint.fetch('direction'))
    fail_graph('master fragment signal does not match master_signal') unless
      endpoint.fetch('signal') == fragment.master_signal
    compare_endpoint!('core master', endpoint, core.fetch('endpoint'))
    {
      'master' => 'core', 'endpoint' => endpoint.fetch('name'),
      'signal' => endpoint.fetch('signal'), 'protocol' => endpoint.fetch('protocol'),
      'external' => endpoint.fetch('direction') == 'external_initiator',
      'required' => endpoint.fetch('required', true)
    }
  end

  def validate_interrupts(fragments, resolved_interrupts)
    endpoints = fragments.values.flat_map(&:interrupt_outputs)
    names = endpoints.map { |endpoint| endpoint.fetch('name') }
    fail_graph('interrupt endpoints contain duplicate names') unless names.uniq.length == names.length
    sources = endpoints.flat_map { |endpoint| endpoint.fetch('sources', []) }
    fail_graph('PLIC source endpoints contain duplicate source IDs') unless sources.uniq.length == sources.length
    expected_sources = resolved_interrupts.map { |interrupt| interrupt.fetch('source') }.sort
    fail_graph('fragment PLIC source set does not match resolved interrupts') unless sources.sort == expected_sources
    cpu_roles = endpoints.filter_map { |endpoint| endpoint['cpu_role'] }
    %w[timer software external].each do |role|
      fail_graph("simple SoC requires exactly one #{role} CPU interrupt endpoint") unless cpu_roles.count(role) == 1
    end
    endpoints.sort_by { |endpoint| endpoint.fetch('name') }.map do |endpoint|
      {
        'endpoint' => endpoint.fetch('name'), 'role' => endpoint.fetch('role'),
        'cpu_role' => endpoint['cpu_role'], 'sources' => endpoint.fetch('sources', []),
        'signal' => endpoint.fetch('signal'), 'signal_kind' => endpoint.fetch('signal_kind', 'level')
      }.compact
    end
  end

  def validate_sidebands(fragments, links)
    endpoints = fragments.values.flat_map(&:sideband_endpoints).to_h do |endpoint|
      [endpoint.fetch('name'), endpoint]
    end
    count = fragments.values.sum { |fragment| fragment.sideband_endpoints.length }
    fail_graph('sideband endpoints contain duplicate names') unless endpoints.length == count
    used = Hash.new(0)
    result = links.sort_by { |link| [link.fetch('from'), link.fetch('to')] }.map do |link|
      source = endpoints[link.fetch('from')]
      sink = endpoints[link.fetch('to')]
      fail_graph("sideband source #{link['from']} does not exist") unless source
      fail_graph("sideband sink #{link['to']} does not exist") unless sink
      fail_graph("sideband #{link['from']} must be a source") unless source.fetch('direction') == 'source'
      fail_graph("sideband #{link['to']} must be a sink") unless sink.fetch('direction') == 'sink'
      fail_graph("sideband kind mismatch for #{link['from']} -> #{link['to']}") unless
        source.fetch('kind') == sink.fetch('kind') && source.fetch('kind') == link.fetch('kind')
      used[source.fetch('name')] += 1
      used[sink.fetch('name')] += 1
      fail_graph("sideband endpoint #{source['name']} has multiple links") if used[source.fetch('name')] > 1
      fail_graph("sideband endpoint #{sink['name']} has multiple links") if used[sink.fetch('name')] > 1
      source_domain = source.fetch('clock_domain')
      destination_domain = sink.fetch('clock_domain')
      implementation = source_domain == destination_domain ? 'direct' : cdc_primitive(source.fetch('kind'))
      requested = link.fetch('cdc', 'auto')
      fail_graph("sideband #{link['from']} -> #{link['to']} requires CDC") if
        requested == 'direct' && implementation != 'direct'
      {
        **link.slice('kind', 'from', 'to', 'cdc'),
        'source_domain' => source_domain, 'destination_domain' => destination_domain,
        'implementation' => implementation
      }
    end
    endpoints.each_value do |endpoint|
      next unless endpoint.fetch('required', false)
      fail_graph("required sideband endpoint #{endpoint['name']} is not connected") if used[endpoint.fetch('name')].zero?
    end
    result
  end

  def cdc_primitive(kind)
    return 'ocn_dma_req_ack_cdc' if kind == 'dma_request'
    fail_graph("no CDC primitive is registered for sideband kind #{kind}")
  end

  def validate_external_ports(fragments, master_fragment)
    owners = Hash.new { |hash, key| hash[key] = [] }
    all = fragments.values.flat_map do |fragment|
      fragment.external_ports.map { |port| [fragment.to_h.fetch('instance_name'), port] }
    end
    if master_fragment
      all.concat(master_fragment.external_ports.map { |port| ['core', port] })
    end
    contracts = {}
    all.each do |owner, port|
      name = port.fetch('name')
      contract = port.slice('kind', 'direction', 'width', 'packed', 'electrical_kind', 'required', 'default_policy')
      fail_graph("external port #{name} has conflicting contracts") if contracts.key?(name) && contracts.fetch(name) != contract
      contracts[name] = contract
      owners[name] << owner
    end
    contracts.keys.sort.map do |name|
      { 'name' => name, 'owners' => owners.fetch(name).sort, **contracts.fetch(name) }
    end
  end

  def compare_endpoint!(label, actual, expected)
    %w[protocol address_width data_width id_width user_width clock_domain].each do |field|
      next unless actual.key?(field) && expected.key?(field)
      fail_graph("#{label} #{field} mismatch") unless actual.fetch(field) == expected.fetch(field)
    end
  end

  def fail_graph(message)
    raise Error, message
  end
end
