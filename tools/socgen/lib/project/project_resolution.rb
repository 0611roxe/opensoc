# frozen_string_literal: true

require_relative '../diagnostics'

# The compiler consumes the schema-2 model. Diagnostics use the resolved
# fabric configuration stored alongside it.
module SocgenProjectResolution
  SCHEMA = 1
  REQUIRED = %w[
    resolution_schema project canonical_project_source input_project
    model config allocation_lock previous_lock diff sources
  ].freeze

  module_function

  def build(value)
    error('project resolution must be a map') unless value.is_a?(Hash)
    document = string_key_copy(value)
    missing = REQUIRED.reject { |field| document.key?(field) }
    unknown = document.keys - REQUIRED
    error("project resolution is missing #{missing.join(',')}") unless missing.empty?
    error("project resolution has unknown fields #{unknown.join(',')}") unless unknown.empty?
    error("unsupported project resolution schema #{document['resolution_schema'].inspect}") unless
      document['resolution_schema'] == SCHEMA
    %w[project canonical_project_source input_project model config allocation_lock previous_lock diff].each do |field|
      error("project resolution #{field} must be a map") unless document[field].is_a?(Hash)
    end
    error('project resolution sources must be a unique string array') unless
      document['sources'].is_a?(Array) && document['sources'].all? { |entry| entry.is_a?(String) } &&
      document['sources'].uniq.length == document['sources'].length
    error('project resolution model name differs from project name') unless
      document.dig('model', 'name') == document.dig('project', 'name')
    error('project resolution config name differs from model name') unless
      document.dig('config', 'name') == document.dig('model', 'name')
    error('project resolution model must use schema 2') unless document.dig('model', 'schema') == 2
    error('resolved fabric config must use schema 1') unless
      document.dig('config', 'schema') == 1
    error('project resolution lacks embedded project provenance') unless
      document.dig('model', 'project_resolution').is_a?(Hash) &&
      document.dig('config', 'project_resolution').is_a?(Hash)
    error('project resolution allocation lock schema mismatch') unless
      document.dig('allocation_lock', 'allocation_schema') == 1
    deep_freeze(document)
  end

  def string_key_copy(value)
    case value
    when Hash
      value.to_h { |key, child| [key.to_s, string_key_copy(child)] }
    when Array
      value.map { |child| string_key_copy(child) }
    else
      value
    end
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

  def error(message)
    raise SocgenDiagnostics::Error.new(
      message, code: 'SOCGEN-E423', context: 'project resolution contract',
      hint: 'fix the project resolver before passing its result to the compiler'
    )
  end
end
