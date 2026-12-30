# frozen_string_literal: true

require 'yaml'
require_relative '../diagnostics'

# Loads the versioned policy that defines the mandatory composition of a SoC.
# The profile is deliberately separate from the IP Catalog: Catalog entries
# describe one IP type, while a platform profile constrains a whole system.
module SocgenPlatformProfileLoader
  SCHEMA_KEYS = %w[schema kind profile_versions role_resolutions interrupt_routes].freeze
  PROFILE_KEYS = %w[schema kind name version required_roles constraints].freeze
  ROLE_KEYS = %w[min max resolution label].freeze
  CONSTRAINT_KEYS = %w[
    controller_protocols console_interrupt_route require_controller_source_capacity
    require_timer_hart_match require_controller_target_capacity
  ].freeze
  IDENTIFIER = /\A[a-z][a-z0-9_]*\z/

  module_function

  def single_profile(root)
    paths = Dir.glob(File.join(root, 'soc/platform_profiles/*.yaml')).reject do |path|
      File.basename(path) == 'profile_schema.yaml'
    end
    fail_profile('no platform is installed, prepare a workspace with soc-workspace', 'project') if paths.empty?
    fail_profile('select one installed platform with --platform', 'project') unless paths.length == 1
    File.basename(paths.first, '.yaml')
  end

  def load(root, name)
    identifier!(name, 'platform profile name')
    schema_path = File.join(root, 'profile_schema.yaml')
    profile_path = File.join(root, "#{name}.yaml")
    schema = load_yaml(schema_path, 'platform profile schema')
    validate_schema(schema)
    profile = load_yaml(profile_path, "platform profile #{name}")
    validate_profile(profile, schema, profile_path)
    deep_freeze(
      'schema' => profile.fetch('schema'),
      'kind' => profile.fetch('kind'),
      'name' => profile.fetch('name'),
      'version' => profile.fetch('version'),
      'required_roles' => profile.fetch('required_roles').sort.to_h,
      'constraints' => profile.fetch('constraints'),
      'source' => profile_path,
      'schema_source' => schema_path,
      'project_template' => profile['project_template']
    )
  rescue Errno::ENOENT, Errno::EACCES => error
    fail_profile("platform profile cannot be read: #{error.message}", name)
  rescue Psych::Exception => error
    fail_profile("invalid YAML: #{error.message}", name)
  end

  def validate_schema(schema)
    map!(schema, 'platform profile schema')
    exact_keys!(schema, SCHEMA_KEYS, 'platform profile schema')
    fail_profile('unsupported platform profile schema', 'profile_schema.yaml') unless schema['schema'] == 1
    fail_profile('invalid platform profile schema kind', 'profile_schema.yaml') unless
      schema['kind'] == 'socgen_platform_profile_schema'
    positive_integer_array!(schema['profile_versions'], 'profile_versions')
    identifier_array!(schema['role_resolutions'], 'role_resolutions')
    identifier_array!(schema['interrupt_routes'], 'interrupt_routes')
  end

  def validate_profile(profile, schema, path)
    label = "platform profile #{File.basename(path)}"
    map!(profile, label)
    exact_keys!(profile, PROFILE_KEYS, label, optional: ['project_template'])
    if profile.key?('project_template')
      template = profile['project_template']
      map!(template, "#{label}.project_template")
      exact_keys!(template, %w[emitter module], "#{label}.project_template")
      emitter = template['emitter']
      fail_profile('project_template.emitter must be a repository-relative Ruby file', label) unless
        emitter.is_a?(String) && emitter.end_with?('.rb') && !emitter.start_with?('/') && !emitter.split('/').include?('..')
      fail_profile('project_template.module must be a Ruby constant path', label) unless
        template['module'].is_a?(String) && template['module'].match?(/\A[A-Z]\w*(?:::[A-Z]\w*)*\z/)
    end
    fail_profile('profile schema must be 1', label) unless profile['schema'] == 1
    fail_profile('profile kind must be socgen_platform_profile', label) unless
      profile['kind'] == 'socgen_platform_profile'
    identifier!(profile['name'], "#{label}.name")
    expected = File.basename(path, '.yaml')
    fail_profile("profile name #{profile['name']} does not match filename #{expected}", label) unless
      profile['name'] == expected
    fail_profile('unsupported platform profile version', label) unless
      schema.fetch('profile_versions').include?(profile['version'])
    map!(profile['required_roles'], "#{label}.required_roles")
    fail_profile('required_roles must not be empty', label) if profile['required_roles'].empty?
    profile['required_roles'].each do |role, contract|
      identifier!(role, "#{label}.required_roles key")
      map!(contract, "#{label}.required_roles.#{role}")
      exact_keys!(contract, ROLE_KEYS, "#{label}.required_roles.#{role}")
      min = contract['min']
      max = contract['max']
      fail_profile("#{role}.min must be a nonnegative integer", label) unless min.is_a?(Integer) && min >= 0
      fail_profile("#{role}.max must be a positive integer", label) unless max.is_a?(Integer) && max.positive?
      fail_profile("#{role}.min exceeds max", label) if min > max
      fail_profile("#{role}.resolution is unsupported", label) unless
        schema.fetch('role_resolutions').include?(contract['resolution'])
      fail_profile("#{role}.label must be a non-empty string", label) unless
        contract['label'].is_a?(String) && !contract['label'].empty?
    end
    constraints = profile['constraints']
    map!(constraints, "#{label}.constraints")
    exact_keys!(constraints, CONSTRAINT_KEYS, "#{label}.constraints")
    identifier_array!(constraints['controller_protocols'], 'controller_protocols')
    fail_profile('console interrupt route is unsupported', label) unless
      schema.fetch('interrupt_routes').include?(constraints['console_interrupt_route'])
    CONSTRAINT_KEYS.grep(/^require_/).each do |key|
      fail_profile("#{key} must be boolean", label) unless [true, false].include?(constraints[key])
    end
  end

  def load_yaml(path, label)
    value = YAML.safe_load(File.read(path), permitted_classes: [], aliases: false)
    fail_profile("#{label} is empty", path) if value.nil?
    value
  end

  def exact_keys!(value, allowed, label, optional: [])
    unknown = value.keys - allowed - optional
    missing = allowed - value.keys
    fail_profile("#{label} has unknown fields: #{unknown.join(',')}", label) unless unknown.empty?
    fail_profile("#{label} is missing fields: #{missing.join(',')}", label) unless missing.empty?
  end

  def map!(value, label)
    fail_profile("#{label} must be a map", label) unless value.is_a?(Hash)
  end

  def identifier!(value, label)
    fail_profile("#{label} must be a lowercase identifier", label) unless
      value.is_a?(String) && value.match?(IDENTIFIER)
  end

  def identifier_array!(value, label)
    fail_profile("#{label} must be a non-empty unique array", label) unless
      value.is_a?(Array) && !value.empty? && value.uniq.length == value.length
    value.each { |entry| identifier!(entry, label) }
  end

  def positive_integer_array!(value, label)
    fail_profile("#{label} must be a non-empty unique positive integer array", label) unless
      value.is_a?(Array) && !value.empty? && value.uniq.length == value.length &&
      value.all? { |entry| entry.is_a?(Integer) && entry.positive? }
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

  def fail_profile(message, context)
    raise SocgenDiagnostics::Error.new(
      message, code: 'SOCGEN-E422', context: context,
      hint: 'select a registered versioned platform profile and fix its required-role policy'
    )
  end
end
