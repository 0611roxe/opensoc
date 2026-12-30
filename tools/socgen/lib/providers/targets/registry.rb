# frozen_string_literal: true

require_relative '../../diagnostics'
require_relative 'fragment'

module SocgenProviders
  class Registry
    def initialize
      @adapters = {}
    end

    def register(name, abi:, adapter:)
      key = normalize_key(name, abi)
      fail_provider("duplicate provider adapter #{name} ABI #{abi}") if @adapters.key?(key)
      fail_provider("provider adapter #{name} must respond to validate and emit") unless
        adapter.respond_to?(:validate) && adapter.respond_to?(:emit)
      @adapters[key] = adapter
      self
    end

    def fetch(name, abi:)
      @adapters.fetch(normalize_key(name, abi)) do
        fail_provider("unknown provider adapter #{name} ABI #{abi}")
      end
    end

    def emit(binding, instance, context)
      adapter = fetch(binding.fetch('adapter'), abi: binding.fetch('abi'))
      adapter.validate(instance, context)
      fragment = adapter.emit(instance, context)
      fail_provider("provider adapter #{binding['adapter']} returned an invalid fragment") unless
        fragment.is_a?(Fragment)
      fragment.bind(binding: binding, instance: instance)
    rescue KeyError => error
      fail_provider("provider binding is missing #{error.key}")
    rescue ArgumentError => error
      fail_provider("provider adapter #{binding['adapter']} returned an invalid fragment: #{error.message}")
    end

    def keys
      @adapters.keys.sort.freeze
    end

    private

    def normalize_key(name, abi)
      fail_provider('provider adapter name must be a lowercase identifier') unless
        name.is_a?(String) && name.match?(/\A[a-z][a-z0-9_]*\z/)
      fail_provider('provider adapter ABI must be a positive integer') unless abi.is_a?(Integer) && abi.positive?
      "#{name}@#{abi}"
    end

    def fail_provider(message)
      raise SocgenDiagnostics::Error.new(
        message, code: 'SOCGEN-E422', context: 'provider adapter registry',
        hint: 'select a registered Catalog binding ABI and a compatible provider variant'
      )
    end
  end
end
