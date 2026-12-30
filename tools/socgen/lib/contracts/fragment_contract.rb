# frozen_string_literal: true

require 'digest'
require 'json'

# Shared validation and canonicalization for target and master provider
# fragments. Adapters may build an unbound fragment; the registry attaches the
# versioned adapter/instance identity before exposing it to a composer.
module SocgenFragmentContract
  ABI = 2
  IDENTIFIER = /\A[a-zA-Z_][a-zA-Z0-9_.]*\z/
  RTL_IDENTIFIER = /\A[a-zA-Z_][a-zA-Z0-9_]*\z/
  SIGNAL_REFERENCE = /\A[a-zA-Z_][a-zA-Z0-9_]*(?:\[[0-9]+\])?\z/
  PROTOCOLS = %w[axi4 ahb_lite apb3 apb4].freeze
  BUS_DIRECTIONS = %w[initiator target external_initiator external_target].freeze
  PORT_DIRECTIONS = %w[input output inout master slave].freeze
  SIGNAL_KINDS = %w[level pulse req_ack bus].freeze

  module_function

  def bind_identity(binding:, instance:)
    adapter = binding.fetch('adapter')
    adapter_abi = binding.fetch('abi')
    instance_name = instance.fetch('name')
    provider_type = instance.fetch('type')
    provider_variant = instance['provider'] || instance.dig('providers', 'rtl') || adapter
    validate_identifier(adapter, 'adapter', rtl: true)
    validate_positive_integer(adapter_abi, 'adapter ABI')
    validate_identifier(instance_name, 'instance name')
    validate_identifier(provider_type, 'provider type', rtl: true)
    raise ArgumentError, 'provider variant must be a non-empty string' unless
      provider_variant.is_a?(String) && !provider_variant.empty?

    {
      'fragment_abi' => ABI,
      'adapter' => adapter,
      'adapter_abi' => adapter_abi,
      'instance_name' => instance_name,
      'provider_type' => provider_type,
      'provider_variant' => provider_variant
    }
  end

  def validate_identity(identity, allow_unbound:)
    return if allow_unbound && identity.values.all?(&:nil?)

    raise ArgumentError, "fragment ABI must be #{ABI}" unless identity['fragment_abi'] == ABI
    validate_identifier(identity['adapter'], 'adapter', rtl: true)
    validate_positive_integer(identity['adapter_abi'], 'adapter ABI')
    validate_identifier(identity['instance_name'], 'instance name')
    validate_identifier(identity['provider_type'], 'provider type', rtl: true)
    raise ArgumentError, 'provider variant must be a non-empty string' unless
      identity['provider_variant'].is_a?(String) && !identity['provider_variant'].empty?
  end

  def validate_text_array(value, field)
    validate_array(value, field)
    value.each_with_index do |entry, index|
      raise ArgumentError, "fragment #{field}[#{index}] must be a non-empty string" unless
        entry.is_a?(String) && !entry.empty?
    end
  end

  def validate_sources(value, field)
    validate_text_array(value, field)
    duplicates = value.group_by(&:itself).select { |_entry, matches| matches.length > 1 }.keys
    raise ArgumentError, "fragment #{field} contains duplicates: #{duplicates.join(',')}" unless duplicates.empty?
  end

  def validate_hash_array(value, field)
    validate_array(value, field)
    value.each_with_index do |entry, index|
      raise ArgumentError, "fragment #{field}[#{index}] must be a hash" unless entry.is_a?(Hash)
      raise ArgumentError, "fragment #{field}[#{index}] keys must be strings" unless entry.keys.all?(String)
    end
  end

  def validate_bus_endpoints(value)
    validate_hash_array(value, 'bus_endpoints')
    validate_unique_names(value, 'bus_endpoints')
    allowed = %w[name direction protocol signal target local_index address_width data_width id_width user_width clock_domain reset_domain required]
    value.each_with_index do |endpoint, index|
      validate_known_keys(endpoint, allowed, "bus_endpoints[#{index}]")
      validate_identifier(endpoint['name'], "bus_endpoints[#{index}].name")
      raise ArgumentError, "bus_endpoints[#{index}].direction is unsupported" unless
        BUS_DIRECTIONS.include?(endpoint['direction'])
      raise ArgumentError, "bus_endpoints[#{index}].protocol is unsupported" unless PROTOCOLS.include?(endpoint['protocol'])
      validate_signal(endpoint['signal'], "bus_endpoints[#{index}].signal")
      validate_identifier(endpoint['clock_domain'], "bus_endpoints[#{index}].clock_domain", rtl: true)
      validate_identifier(endpoint['reset_domain'], "bus_endpoints[#{index}].reset_domain", rtl: true) if endpoint.key?('reset_domain')
      %w[address_width data_width].each do |width|
        validate_positive_integer(endpoint[width], "bus_endpoints[#{index}].#{width}") if endpoint.key?(width)
      end
      %w[id_width user_width].each do |width|
        validate_nonnegative_integer(endpoint[width], "bus_endpoints[#{index}].#{width}") if endpoint.key?(width)
      end
      validate_boolean(endpoint['required'], "bus_endpoints[#{index}].required") if endpoint.key?('required')
    end
  end

  def validate_external_ports(value)
    validate_hash_array(value, 'external_ports')
    validate_unique_names(value, 'external_ports')
    allowed = %w[name kind direction width packed instance electrical_kind required default_policy]
    value.each_with_index do |port, index|
      validate_known_keys(port, allowed, "external_ports[#{index}]")
      validate_identifier(port['name'], "external_ports[#{index}].name", rtl: true)
      raise ArgumentError, "external_ports[#{index}].direction is unsupported" unless PORT_DIRECTIONS.include?(port['direction'])
      kind = port.fetch('kind', 'signal')
      raise ArgumentError, "external_ports[#{index}].kind is unsupported" unless %w[signal bus].include?(kind)
      if kind == 'bus'
        raise ArgumentError, "external_ports[#{index}] bus direction must be master or slave" unless
          %w[master slave].include?(port['direction'])
      else
        validate_positive_integer(port['width'], "external_ports[#{index}].width")
        if port.key?('default_policy')
          policy = port['default_policy']
          raise ArgumentError, "external_ports[#{index}].default_policy is unsupported" unless
            %w[idle_low idle_high clock_100ns reset_vector].include?(policy)
          raise ArgumentError, "external_ports[#{index}] output cannot have a default policy" unless
            port['direction'] == 'input'
        end
      end
      validate_boolean(port['packed'], "external_ports[#{index}].packed") if port.key?('packed')
      validate_boolean(port['required'], "external_ports[#{index}].required") if port.key?('required')
    end
  end

  def validate_interrupt_endpoints(value, field)
    validate_hash_array(value, field)
    validate_unique_names(value, field)
    allowed = %w[name role cpu_role signal width sources source_domain destination_domain signal_kind required]
    value.each_with_index do |endpoint, index|
      validate_known_keys(endpoint, allowed, "#{field}[#{index}]")
      validate_identifier(endpoint['name'], "#{field}[#{index}].name")
      validate_identifier(endpoint['role'], "#{field}[#{index}].role", rtl: true)
      validate_signal(endpoint['signal'], "#{field}[#{index}].signal")
      validate_positive_integer(endpoint['width'], "#{field}[#{index}].width") if endpoint.key?('width')
      if endpoint.key?('sources')
        validate_array(endpoint['sources'], "#{field}[#{index}].sources")
        endpoint['sources'].each { |source| validate_positive_integer(source, "#{field}[#{index}].source") }
        raise ArgumentError, "#{field}[#{index}].sources contains duplicates" unless endpoint['sources'].uniq.length == endpoint['sources'].length
      end
      %w[source_domain destination_domain].each do |domain|
        validate_identifier(endpoint[domain], "#{field}[#{index}].#{domain}", rtl: true) if endpoint.key?(domain)
      end
      signal_kind = endpoint.fetch('signal_kind', 'level')
      raise ArgumentError, "#{field}[#{index}].signal_kind is unsupported" unless SIGNAL_KINDS.include?(signal_kind)
      validate_boolean(endpoint['required'], "#{field}[#{index}].required") if endpoint.key?('required')
    end
  end

  def validate_initiator_endpoints(value)
    validate_hash_array(value, 'initiator_endpoints')
    validate_unique_names(value, 'initiator_endpoints')
    allowed = %w[name protocol signal clock_domain reset_domain address_width data_width id_width user_width required]
    value.each_with_index do |endpoint, index|
      validate_known_keys(endpoint, allowed, "initiator_endpoints[#{index}]")
      validate_identifier(endpoint['name'], "initiator_endpoints[#{index}].name")
      raise ArgumentError, "initiator_endpoints[#{index}].protocol is unsupported" unless PROTOCOLS.include?(endpoint['protocol'])
      validate_signal(endpoint['signal'], "initiator_endpoints[#{index}].signal") if endpoint.key?('signal')
      validate_identifier(endpoint['clock_domain'], "initiator_endpoints[#{index}].clock_domain", rtl: true)
      %w[address_width data_width].each do |width|
        validate_positive_integer(endpoint[width], "initiator_endpoints[#{index}].#{width}") if endpoint.key?(width)
      end
      %w[id_width user_width].each do |width|
        validate_nonnegative_integer(endpoint[width], "initiator_endpoints[#{index}].#{width}") if endpoint.key?(width)
      end
      validate_boolean(endpoint['required'], "initiator_endpoints[#{index}].required") if endpoint.key?('required')
    end
  end

  def validate_sideband_endpoints(value)
    validate_hash_array(value, 'sideband_endpoints')
    validate_unique_names(value, 'sideband_endpoints')
    allowed = %w[name kind direction request single ack signal width clock_domain reset_domain signal_kind required]
    value.each_with_index do |endpoint, index|
      validate_known_keys(endpoint, allowed, "sideband_endpoints[#{index}]")
      validate_identifier(endpoint['name'], "sideband_endpoints[#{index}].name")
      validate_identifier(endpoint['kind'], "sideband_endpoints[#{index}].kind", rtl: true)
      raise ArgumentError, "sideband_endpoints[#{index}].direction is unsupported" unless
        %w[source sink].include?(endpoint['direction'])
      validate_identifier(endpoint['clock_domain'], "sideband_endpoints[#{index}].clock_domain", rtl: true)
      %w[request single ack signal].each do |signal|
        validate_signal(endpoint[signal], "sideband_endpoints[#{index}].#{signal}") if endpoint.key?(signal)
      end
      validate_positive_integer(endpoint['width'], "sideband_endpoints[#{index}].width") if endpoint.key?('width')
      validate_boolean(endpoint['required'], "sideband_endpoints[#{index}].required") if endpoint.key?('required')
    end
  end

  def validate_connections(value, field)
    validate_hash_array(value, field)
    allowed = %w[name kind from to required default_policy]
    value.each_with_index do |connection, index|
      validate_known_keys(connection, allowed, "#{field}[#{index}]")
      validate_identifier(connection['name'], "#{field}[#{index}].name") if connection.key?('name')
      validate_identifier(connection['kind'], "#{field}[#{index}].kind", rtl: true)
      validate_identifier(connection['from'], "#{field}[#{index}].from")
      validate_identifier(connection['to'], "#{field}[#{index}].to")
      validate_boolean(connection['required'], "#{field}[#{index}].required") if connection.key?('required')
    end
  end

  def canonicalize_hash(identity, payload, endpoint_fields:)
    result = identity.merge(payload)
    endpoint_fields.each do |field|
      result[field] = result.fetch(field).sort_by { |entry| [entry.fetch('name', ''), JSON.generate(canonical(entry))] }
    end
    canonical(result)
  end

  def fingerprint(value)
    Digest::SHA256.hexdigest(JSON.generate(canonical(value)))
  end

  def deep_freeze(value)
    case value
    when Hash
      value.each { |key, child| deep_freeze(key); deep_freeze(child) }
    when Array
      value.each { |child| deep_freeze(child) }
    end
    value.freeze
  end

  def canonical(value)
    case value
    when Hash
      value.keys.sort.to_h { |key| [key, canonical(value.fetch(key))] }
    when Array
      value.map { |entry| canonical(entry) }
    else
      value
    end
  end

  def validate_array(value, field)
    raise ArgumentError, "fragment #{field} must be an array" unless value.is_a?(Array)
  end

  def validate_unique_names(value, field)
    names = value.map { |entry| entry['name'] }
    duplicates = names.compact.group_by(&:itself).select { |_name, matches| matches.length > 1 }.keys
    raise ArgumentError, "fragment #{field} contains duplicate names: #{duplicates.join(',')}" unless duplicates.empty?
  end

  def validate_known_keys(value, allowed, field)
    unknown = value.keys - allowed
    raise ArgumentError, "fragment #{field} contains unknown fields: #{unknown.join(',')}" unless unknown.empty?
  end

  def validate_identifier(value, field, rtl: false)
    pattern = rtl ? RTL_IDENTIFIER : IDENTIFIER
    raise ArgumentError, "#{field} must be a valid identifier" unless value.is_a?(String) && value.match?(pattern)
  end

  def validate_signal(value, field)
    raise ArgumentError, "#{field} must be a valid signal reference" unless
      value.is_a?(String) && value.match?(SIGNAL_REFERENCE)
  end

  def validate_positive_integer(value, field)
    raise ArgumentError, "#{field} must be a positive integer" unless value.is_a?(Integer) && value.positive?
  end

  def validate_nonnegative_integer(value, field)
    raise ArgumentError, "#{field} must be a non-negative integer" unless value.is_a?(Integer) && value >= 0
  end

  def validate_boolean(value, field)
    raise ArgumentError, "#{field} must be boolean" unless [true, false].include?(value)
  end
end
