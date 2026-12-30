# frozen_string_literal: true

require_relative '../diagnostics'

module SocgenSchemaValidator
  BACKENDS = %w[
    composition generic_fabric typed_fabric topology_only
  ].freeze

  module_function

  def validate_top_level(config, schemas: [1])
    error('top level must be a map') unless config.is_a?(Hash)
    error("unsupported schema #{config['schema']}") unless schemas.include?(config['schema'])
    name = config['name'].to_s
    error('name must be a non-empty identifier') unless name.match?(/\A[a-zA-Z][a-zA-Z0-9_]*\z/)
    backend = config.fetch('backend', 'topology_only').to_s
    error("unsupported backend #{backend}") unless BACKENDS.include?(backend)
    %w[fabric masters targets regions software].each do |field|
      error("missing required top-level field #{field}") unless config.key?(field)
    end
    { schema: config.fetch('schema'), name: name, backend: backend }.freeze
  end

  def error(message)
    raise SocgenDiagnostics::Error.new(message, code: 'SOCGEN-E110', context: 'top-level schema')
  end
end
