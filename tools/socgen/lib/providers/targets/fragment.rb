# frozen_string_literal: true

require_relative '../../contracts/fragment_contract'

# Immutable output of one instance-level provider adapter. The top composer is
# the only owner of ordering and cross-instance wiring.
module SocgenProviders
  class Fragment
    IDENTITY_FIELDS = %w[
      fragment_abi adapter adapter_abi instance_name provider_type provider_variant
    ].freeze
    FIELDS = %i[
      bus_endpoints declarations instances external_ports interrupt_inputs interrupt_outputs
      initiator_endpoints sideband_endpoints design_sources simulation_sources
      required_connections optional_connections
    ].freeze

    attr_reader(*FIELDS)

    def initialize(**values)
      identity_values = values.select { |key, _value| IDENTITY_FIELDS.include?(key.to_s) }
      payload_values = values.reject { |key, _value| IDENTITY_FIELDS.include?(key.to_s) }
      unknown = payload_values.keys - FIELDS
      raise ArgumentError, "unknown fragment fields: #{unknown.join(',')}" unless unknown.empty?

      @identity = IDENTITY_FIELDS.to_h { |field| [field, identity_values[field.to_sym] || identity_values[field]] }
      SocgenFragmentContract.validate_identity(@identity, allow_unbound: true)
      FIELDS.each do |field|
        value = payload_values.fetch(field, [])
        raise ArgumentError, "fragment #{field} must be an array" unless value.is_a?(Array)
        instance_variable_set("@#{field}", SocgenFragmentContract.deep_freeze(deep_copy(value)))
      end
      validate_payload!
      @identity = SocgenFragmentContract.deep_freeze(@identity)
      freeze
    end

    def bound?
      !@identity.fetch('adapter').nil?
    end

    def bind(binding:, instance:)
      raise ArgumentError, 'fragment is already bound' if bound?

      self.class.new(**FIELDS.to_h { |field| [field, public_send(field)] },
                     **SocgenFragmentContract.bind_identity(binding: binding, instance: instance))
    end

    def to_h
      payload = FIELDS.to_h { |field| [field.to_s, public_send(field)] }
      value = SocgenFragmentContract.canonicalize_hash(
        @identity, payload,
        endpoint_fields: %w[bus_endpoints external_ports interrupt_inputs interrupt_outputs
                            initiator_endpoints sideband_endpoints required_connections optional_connections]
      )
      SocgenFragmentContract.deep_freeze(value)
    end

    def fingerprint
      SocgenFragmentContract.fingerprint(to_h)
    end

    private

    def validate_payload!
      SocgenFragmentContract.validate_bus_endpoints(bus_endpoints)
      SocgenFragmentContract.validate_text_array(declarations, 'declarations')
      SocgenFragmentContract.validate_text_array(instances, 'instances')
      SocgenFragmentContract.validate_external_ports(external_ports)
      SocgenFragmentContract.validate_interrupt_endpoints(interrupt_inputs, 'interrupt_inputs')
      SocgenFragmentContract.validate_interrupt_endpoints(interrupt_outputs, 'interrupt_outputs')
      SocgenFragmentContract.validate_initiator_endpoints(initiator_endpoints)
      SocgenFragmentContract.validate_sideband_endpoints(sideband_endpoints)
      SocgenFragmentContract.validate_sources(design_sources, 'design_sources')
      SocgenFragmentContract.validate_sources(simulation_sources, 'simulation_sources')
      SocgenFragmentContract.validate_connections(required_connections, 'required_connections')
      SocgenFragmentContract.validate_connections(optional_connections, 'optional_connections')
    end

    def deep_copy(value)
      Marshal.load(Marshal.dump(value))
    end
  end
end
