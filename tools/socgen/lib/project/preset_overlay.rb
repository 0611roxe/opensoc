# frozen_string_literal: true

require 'digest'
require 'pathname'
require 'yaml'
require_relative '../diagnostics'
require_relative 'project_schema_validator'

# Expands a small, strict preset overlay into a complete ProjectSpec v2. Named
# collections merge by instance key; arrays are values and are always replaced.
module SocgenPresetOverlay
  TOP_KEYS = %w[preset_schema kind name base overrides].freeze
  OVERRIDE_KEYS = %w[
    base_profile platform_profile system cpu clock_domains address_pools memories islands peripherals
    software simulation features
  ].freeze
  NAMED_COLLECTIONS = %w[clock_domains address_pools memories islands peripherals].freeze
  RECORDS = %w[system cpu software simulation features].freeze
  ROOTS = %w[soc/projects soc/presets].freeze
  MAX_DEPTH = 8

  module_function

  def expand(path, root:)
    absolute = File.expand_path(path)
    repository = File.realpath(root)
    project, sources, overlay_name = expand_file(absolute, repository, [], 0)
    source_contract = sources.uniq.map do |source|
      { 'path' => relative(source, repository), 'sha256' => Digest::SHA256.file(source).hexdigest }
    end
    project['preset_provenance'] = {
      'schema' => 1, 'name' => overlay_name,
      'overlay_sha256' => Digest::SHA256.file(absolute).hexdigest,
      'sources' => source_contract
    }
    SocgenProjectSchemaValidator.validate(project)
    deep_freeze(
      # Return a complete user-form ProjectSpec. The resolver owns the single
      # terminal normalization pass; feeding its normalized address/IRQ records
      # back into the schema parser would make expansion non-composable.
      'project' => project,
      'sources' => source_contract,
      'overlay_sha256' => Digest::SHA256.file(absolute).hexdigest,
      'name' => overlay_name
    )
  rescue Errno::ENOENT, Errno::EACCES => exception
    error("preset source cannot be read: #{exception.message}")
  rescue Psych::Exception => exception
    error("preset YAML is invalid: #{exception.message.lines.first.strip}")
  end

  def expand_file(path, root, stack, depth)
    error("preset overlay nesting exceeds #{MAX_DEPTH}") if depth > MAX_DEPTH
    canonical = File.realpath(path)
    constrain_path(canonical, root)
    error("preset overlay cycle: #{(stack + [canonical]).map { |entry| relative(entry, root) }.join(' -> ')}") if
      stack.include?(canonical)
    document = YAML.safe_load(File.read(canonical), permitted_classes: [], aliases: false)
    unless document.is_a?(Hash) && document['kind'] == 'socgen_project_overlay'
      validated = SocgenProjectSchemaValidator.validate(document)
      error("preset base #{relative(canonical, root)} must use project schema 2") unless validated['schema'] == 2
      # Keep the user-form representation for subsequent overlay application;
      # normalized address/IRQ records are terminal validator output and are
      # intentionally not fed back through the schema parser.
      return [deep_copy(document), [canonical], nil]
    end

    reject_unknown(document, TOP_KEYS, 'preset')
    error('preset.preset_schema must be 1') unless document['preset_schema'] == 1
    error('preset.name must be a lowercase identifier') unless
      document['name'].to_s.match?(/\A[a-z][a-z0-9_]*\z/)
    base = repository_path(document['base'], root, 'preset.base')
    overrides = document.fetch('overrides', {})
    error('preset.overrides must be a map') unless overrides.is_a?(Hash)
    reject_unknown(overrides, OVERRIDE_KEYS, 'preset.overrides')
    base_project, sources, = expand_file(base, root, stack + [canonical], depth + 1)
    project = apply(base_project, overrides)
    project['name'] = document.fetch('name')
    [project, sources + [canonical], document.fetch('name')]
  end

  def apply(base, overrides)
    project = deep_copy(base)
    overrides.each do |section, value|
      case section
      when *NAMED_COLLECTIONS
        error("preset.overrides.#{section} must be a map") unless value.is_a?(Hash)
        destination = project.fetch(section, {})
        error("base project #{section} must be a map") unless destination.is_a?(Hash)
        value.each do |name, record|
          error("preset.overrides.#{section}.#{name} must be a map") unless record.is_a?(Hash)
          current = destination.fetch(name.to_s, {})
          error("base #{section}.#{name} must be a map") unless current.is_a?(Hash)
          destination[name.to_s] = merge_record(current, record)
        end
        project[section] = destination
      when *RECORDS
        error("preset.overrides.#{section} must be a map") unless value.is_a?(Hash)
        current = project.fetch(section, {})
        error("base project #{section} must be a map") unless current.is_a?(Hash)
        project[section] = merge_record(current, value)
      else
        project[section] = deep_copy(value)
      end
    end
    project
  end

  def merge_record(base, override)
    result = deep_copy(base)
    override.each do |key, value|
      current = result[key.to_s]
      result[key.to_s] = if current.is_a?(Hash) && value.is_a?(Hash)
                           merge_record(current, value)
                         else
                           deep_copy(value)
                         end
    end
    result
  end

  def repository_path(value, root, label)
    error("#{label} must be a repository-relative YAML path") unless
      value.is_a?(String) && value.end_with?('.yaml') && !value.start_with?('/') &&
      !value.split('/').include?('..')
    File.join(root, value)
  end

  def constrain_path(path, root)
    relative_path = relative(path, root)
    allowed = ROOTS.any? { |prefix| relative_path == prefix || relative_path.start_with?("#{prefix}/") }
    error("preset source is outside approved roots: #{relative_path}") unless allowed && path.end_with?('.yaml')
  end

  def relative(path, root)
    value = Pathname.new(path).relative_path_from(Pathname.new(root)).to_s.tr('\\', '/')
    error("preset source escapes repository: #{value}") if value == '..' || value.start_with?('../')
    value
  end

  def reject_unknown(value, allowed, label)
    error("#{label} must be a map") unless value.is_a?(Hash)
    unknown = value.keys.map(&:to_s) - allowed
    error("#{label} has unknown fields: #{unknown.sort.join(', ')}") unless unknown.empty?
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

  def error(message)
    raise SocgenDiagnostics::Error.new(
      message, code: 'SOCGEN-E423', context: 'preset overlay expansion',
      hint: 'use a schema-1 overlay, an approved base project and named instance overrides'
    )
  end
end
