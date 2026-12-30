# frozen_string_literal: true

require_relative '../../contracts/fragment_contract'

module SocgenMasterProviders
  class Fragment
    IDENTITY_FIELDS = %w[
      fragment_abi adapter adapter_abi instance_name provider_type provider_variant
    ].freeze
    ARRAY_FIELDS = %i[
      bus_endpoints interrupt_inputs interrupt_outputs sideband_endpoints external_ports
      ports declarations instances design_sources simulation_sources
      required_connections optional_connections
    ].freeze

    attr_reader :top_suffix, :master_signal, *ARRAY_FIELDS

    def initialize(top_suffix:, master_signal:, **values)
      identity_values = values.select { |key, _value| IDENTITY_FIELDS.include?(key.to_s) }
      payload_values = values.reject { |key, _value| IDENTITY_FIELDS.include?(key.to_s) }
      unknown = payload_values.keys - ARRAY_FIELDS
      raise ArgumentError, "unknown master fragment fields: #{unknown.join(',')}" unless unknown.empty?

      @top_suffix = top_suffix.to_s.freeze
      @master_signal = master_signal.to_s.freeze
      SocgenFragmentContract.validate_identifier(@top_suffix, 'master fragment top_suffix', rtl: true)
      SocgenFragmentContract.validate_identifier(@master_signal, 'master fragment master_signal', rtl: true)
      @identity = IDENTITY_FIELDS.to_h { |field| [field, identity_values[field.to_sym] || identity_values[field]] }
      SocgenFragmentContract.validate_identity(@identity, allow_unbound: true)
      ARRAY_FIELDS.each do |field|
        value = payload_values.fetch(field, [])
        raise ArgumentError, "master fragment #{field} must be an array" unless value.is_a?(Array)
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
      raise ArgumentError, 'master fragment is already bound' if bound?

      self.class.new(
        top_suffix: top_suffix, master_signal: master_signal,
        **ARRAY_FIELDS.to_h { |field| [field, public_send(field)] },
        **SocgenFragmentContract.bind_identity(binding: binding, instance: instance)
      )
    end

    def to_h
      payload = {
        'top_suffix' => top_suffix, 'master_signal' => master_signal,
        **ARRAY_FIELDS.to_h { |field| [field.to_s, public_send(field)] }
      }
      value = SocgenFragmentContract.canonicalize_hash(
        @identity, payload,
        endpoint_fields: %w[bus_endpoints interrupt_inputs interrupt_outputs sideband_endpoints
                            external_ports required_connections optional_connections]
      )
      SocgenFragmentContract.deep_freeze(value)
    end

    def fingerprint
      SocgenFragmentContract.fingerprint(to_h)
    end

    private

    def validate_payload!
      SocgenFragmentContract.validate_bus_endpoints(bus_endpoints)
      SocgenFragmentContract.validate_interrupt_endpoints(interrupt_inputs, 'interrupt_inputs')
      SocgenFragmentContract.validate_interrupt_endpoints(interrupt_outputs, 'interrupt_outputs')
      SocgenFragmentContract.validate_sideband_endpoints(sideband_endpoints)
      SocgenFragmentContract.validate_external_ports(external_ports)
      SocgenFragmentContract.validate_text_array(ports, 'ports')
      SocgenFragmentContract.validate_text_array(declarations, 'declarations')
      SocgenFragmentContract.validate_text_array(instances, 'instances')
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
