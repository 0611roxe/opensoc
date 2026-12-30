# frozen_string_literal: true

require_relative '../../diagnostics'
require_relative 'fragment'

module SocgenProviders
  class Base
    def initialize(type:, protocols:)
      @type = type
      @protocols = protocols.freeze
    end

    def validate(instance, context)
      fail_provider("adapter expected #{@type}, got #{instance['type']}") unless instance['type'] == @type
      fail_provider("#{instance['name']} protocol #{instance['protocol']} is unsupported") unless
        @protocols.include?(instance['protocol'])
      %w[name target clock_domain parameters].each do |field|
        fail_provider("#{instance['name'] || @type} is missing #{field}") unless instance.key?(field)
      end
      fail_provider('provider context must contain target_endpoint') unless context[:target_endpoint].respond_to?(:call)
    end

    private

    def clock(instance, context, role = 'bus')
      resolver = context.fetch(:clock_signal)
      resolver.call(instance.fetch('clock_bindings', {}).fetch(role, instance.fetch('clock_domain')))
    end

    def reset(instance, context, role = 'bus')
      resolver = context.fetch(:reset_signal)
      resolver.call(instance.fetch('reset_bindings', {}).fetch(role, instance.fetch('clock_domain')))
    end

    def endpoint(instance, context)
      context.fetch(:target_endpoint).call(instance.fetch('target'))
    end

    def target_bus_endpoint(instance, context)
      target = endpoint(instance, context)
      result = {
        'name' => "#{instance.fetch('name')}.bus",
        'direction' => 'target',
        'protocol' => instance.fetch('protocol'),
        'signal' => bus(instance),
        'target' => instance.fetch('target'),
        'clock_domain' => instance.fetch('clock_bindings', {}).fetch('bus', instance.fetch('clock_domain')),
        'reset_domain' => instance.fetch('reset_bindings', {}).fetch('bus', instance.fetch('clock_domain')),
        'required' => true
      }
      result['local_index'] = instance.fetch('local_index') if instance.key?('local_index')
      %w[address_width data_width id_width user_width].each do |field|
        result[field] = target.fetch(field) if target.key?(field)
      end
      result
    end

    def bus(instance)
      signal = "provider_#{instance.fetch('target')}"
      signal += "[#{instance.fetch('local_index')}]" if instance.key?('local_index')
      signal
    end

    def external(instance, suffix)
      "#{instance.fetch('name')}_#{suffix}"
    end

    def fail_provider(message)
      raise SocgenDiagnostics::Error.new(
        message, code: 'SOCGEN-E530', context: 'provider adapter',
        hint: 'fix the resolved instance binding or select a compatible adapter'
      )
    end
  end
end
