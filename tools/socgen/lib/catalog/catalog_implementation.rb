# frozen_string_literal: true

require_relative '../diagnostics'

# Canonical, immutable implementation view used below the Catalog loader.
# The resolver, planner and emitters use the same variant and provider binding.
module SocgenCatalogImplementation
  SCHEMA = 1

  module_function

  def build(entry)
    canonical = entry.fetch('implementation')
    deep_freeze(
      'schema' => SCHEMA,
      'adapter_contract' => deep_copy(canonical.fetch('adapter_contract')),
      'software_adapter' => canonical.fetch('software_adapter'),
      'default_variant' => canonical.fetch('default_variant'),
      'variants' => deep_copy(canonical.fetch('variants'))
    )
  rescue KeyError => error
    fail_contract("Catalog implementation is missing #{error.key}")
  end

  def contract(entry)
    value = entry['implementation_contract']
    fail_contract("Catalog entry #{entry['type'] || '<unknown>'} lacks canonical implementation contract") unless
      value.is_a?(Hash) && value['schema'] == SCHEMA
    value
  end

  def select(entry, requested = nil)
    value = contract(entry)
    name = requested || value.fetch('default_variant')
    variant = value.fetch('variants')[name]
    fail_contract("Catalog entry #{entry.fetch('type')} has unknown implementation variant #{name}") unless variant
    deep_freeze({ 'name' => name, **deep_copy(variant) })
  end

  def deep_copy(value)
    case value
    when Hash then value.to_h { |key, child| [key.to_s, deep_copy(child)] }
    when Array then value.map { |child| deep_copy(child) }
    else value
    end
  end

  def deep_freeze(value)
    case value
    when Hash then value.each { |key, child| deep_freeze(key); deep_freeze(child) }
    when Array then value.each { |child| deep_freeze(child) }
    end
    value.freeze
  end

  def fail_contract(message)
    raise SocgenDiagnostics::Error.new(
      message, code: 'SOCGEN-E422', context: 'Catalog implementation contract',
      hint: 'declare one adapter contract, a software adapter and versioned implementation variants'
    )
  end
end
