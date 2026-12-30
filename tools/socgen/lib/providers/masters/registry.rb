# frozen_string_literal: true

require_relative '../../diagnostics'
require_relative 'fragment'

module SocgenMasterProviders
  class Registry
    def initialize
      @adapters = {}
    end

    def register(name, abi:, adapter:)
      key = key(name, abi)
      fail_adapter("duplicate master adapter #{key}") if @adapters.key?(key)
      @adapters[key] = adapter
      self
    end

    def emit(binding, instance, context)
      adapter = @adapters.fetch(key(binding.fetch('adapter'), binding.fetch('abi'))) do
        fail_adapter("unknown master adapter #{binding['adapter']} ABI #{binding['abi']}")
      end
      adapter.validate(instance, context)
      fragment = adapter.emit(instance, context)
      fail_adapter('master adapter returned an invalid fragment') unless fragment.is_a?(Fragment)
      fragment.bind(binding: binding, instance: instance)
    rescue KeyError => error
      fail_adapter("master binding is missing #{error.key}")
    rescue ArgumentError => error
      fail_adapter("master adapter returned an invalid fragment: #{error.message}")
    end

    def keys
      @adapters.keys.sort.freeze
    end

    private

    def key(name, abi)
      fail_adapter('master adapter name is invalid') unless name.to_s.match?(/\A[a-z][a-z0-9_]*\z/)
      fail_adapter('master adapter ABI is invalid') unless abi.is_a?(Integer) && abi.positive?
      "#{name}@#{abi}"
    end

    def fail_adapter(message)
      raise SocgenDiagnostics::Error.new(
        message, code: 'SOCGEN-E531', context: 'master provider adapter',
        hint: 'select a registered core Catalog binding with a compatible AXI endpoint'
      )
    end
  end
end
