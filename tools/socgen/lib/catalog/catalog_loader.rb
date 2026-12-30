# frozen_string_literal: true

require 'yaml'
require_relative 'catalog_implementation'
require_relative '../diagnostics'

# Strict loader for the versioned SoC IP catalog. Catalog files are maintainer
# inputs, so accepting an unknown key here would silently change generated RTL
# and software contracts later in the pipeline.
module SocgenCatalogLoader
  SCHEMA_KEYS = %w[
    schema kind catalog_version entry_schema entry_versions entry_kinds protocols interface_roles
    data_widths id_widths interrupt_triggers interrupt_roles cdc_capabilities address_pools clock_domains
    provider_roles optional_provider_roles provider_catalog provider_adapters parameter_types system_roles
  ].freeze
  ENTRY_KEYS = %w[
    schema kind type version system_roles instances interface address region interrupts clocking
    implementation parameters dependencies conflicts
  ].freeze
  OPTIONAL_ENTRY_KEYS = %w[initiator].freeze
  INSTANCES_KEYS = %w[min max].freeze
  INTERFACE_KEYS = %w[
    role protocols data_widths id_widths default_protocol default_data_width default_id_width
  ].freeze
  INITIATOR_KEYS = %w[protocol data_width id_width clock_domain security name_suffix].freeze
  ADDRESS_KEYS = %w[pool default_size alignment aliases discrete_windows].freeze
  REGION_KEYS = %w[kind cacheable executable idempotent].freeze
  INTERRUPT_KEYS = %w[count trigger role optional].freeze
  CLOCKING_KEYS = %w[allowed_domains target_local_cdc].freeze
  PARAMETER_KEYS = %w[type default min max values user_visible].freeze
  BINDING_KEYS = %w[
    adapter abi bus_endpoints clock_roles reset_roles clock_defaults reset_defaults
    interrupt_outputs external_ports default_connections provider_class composition
  ].freeze
  BUS_ENDPOINT_KEYS = %w[name role].freeze
  INTERRUPT_OUTPUT_KEYS = %w[name trigger role].freeze
  EXTERNAL_PORT_KEYS = %w[name direction width].freeze
  DEFAULT_CONNECTION_KEYS = %w[kind from to_type to].freeze
  IMPLEMENTATION_KEYS = %w[adapter_contract software_adapter default_variant variants].freeze
  IMPLEMENTATION_VARIANT_KEYS = %w[providers source_bundle].freeze
  IDENTIFIER = /\A[a-z][a-z0-9_]*\z/

  module_function

  # Resolver-facing API: return an immutable type-name to normalized-entry map.
  # Use load when the caller also needs the catalog schema/version envelope.
  def load_directory(root)
    load(root).fetch('entries')
  end

  def load(root)
    schema_path = File.join(root, 'catalog_schema.yaml')
    schema = load_yaml(schema_path, 'catalog schema')
    validate_schema(schema)

    core_root = File.join(root, 'cores')
    core_schema = File.join(root, 'core_schema.yaml')
    paths = Dir.glob(File.join(root, '**', '*.yaml')).reject do |path|
      path == schema_path || path == core_schema || path.start_with?("#{core_root}#{File::SEPARATOR}")
    end.sort
    error('catalog contains no IP entries', context: root) if paths.empty?
    entries = {}
    paths.each do |path|
      entry = load_yaml(path, 'catalog entry')
      validate_entry(entry, schema, path)
      type = entry.fetch('type')
      error("duplicate catalog type #{type}", context: path) if entries.key?(type)
      entries[type] = entry
    end
    validate_references(entries)

    deep_freeze(
      'schema' => schema.fetch('entry_schema'),
      'kind' => 'socgen_ip_catalog',
      'catalog_version' => schema.fetch('catalog_version'),
      'entries' => entries.sort.to_h
    )
  rescue Errno::ENOENT, Errno::EACCES => e
    error("catalog cannot be read: #{e.message}", context: root)
  end

  def validate_schema(schema)
    map!(schema, 'catalog schema')
    exact_keys!(schema, SCHEMA_KEYS, 'catalog schema')
    integer!(schema['schema'], 'catalog schema.schema', minimum: 1)
    error('unsupported catalog schema', context: 'catalog schema.schema') unless schema['schema'] == 1
    error('catalog schema kind must be socgen_ip_catalog_schema', context: 'catalog schema.kind') unless
      schema['kind'] == 'socgen_ip_catalog_schema'
    integer!(schema['catalog_version'], 'catalog schema.catalog_version', minimum: 1)
    error('unsupported catalog version', context: 'catalog schema.catalog_version') unless
      schema['catalog_version'] == 2
    integer!(schema['entry_schema'], 'catalog schema.entry_schema', minimum: 1)
    error('unsupported catalog entry schema', context: 'catalog schema.entry_schema') unless
      schema['entry_schema'] == 2
    positive_integer_array!(schema['entry_versions'], 'catalog schema.entry_versions')
    %w[entry_kinds protocols interface_roles interrupt_triggers interrupt_roles cdc_capabilities address_pools
       clock_domains provider_roles parameter_types].each do |field|
      identifier_array!(schema[field], "catalog schema.#{field}")
    end
    identifier_array!(schema['system_roles'], 'catalog schema.system_roles')
    positive_width_array!(schema['data_widths'], 'catalog schema.data_widths')
    nonnegative_width_array!(schema['id_widths'], 'catalog schema.id_widths')
    identifier_array!(schema['optional_provider_roles'], 'catalog schema.optional_provider_roles', allow_empty: true)
    required_roles = schema.fetch('provider_roles')
    error('catalog provider roles must be rtl, simulation and software', context: 'catalog schema.provider_roles') unless
      required_roles.sort == %w[rtl simulation software]
    overlap = required_roles & schema.fetch('optional_provider_roles')
    error("provider role is both required and optional: #{overlap.join(',')}", context: 'catalog schema') unless overlap.empty?
    provider_roles = required_roles + schema.fetch('optional_provider_roles')
    map!(schema['provider_catalog'], 'catalog schema.provider_catalog')
    exact_keys!(schema['provider_catalog'], provider_roles, 'catalog schema.provider_catalog')
    schema['provider_catalog'].each do |role, providers|
      identifier_array!(providers, "catalog schema.provider_catalog.#{role}")
    end
    identifier_array!(schema['provider_adapters'], 'catalog schema.provider_adapters')
    schema
  end

  def validate_entry(entry, schema, path)
    label = "catalog entry #{File.basename(path)}"
    map!(entry, label)
    unknown_keys!(entry, ENTRY_KEYS + OPTIONAL_ENTRY_KEYS, label)
    missing = ENTRY_KEYS - entry.keys
    error("missing required fields: #{missing.join(',')}", context: label) unless missing.empty?
    integer!(entry['schema'], "#{label}.schema", minimum: 1)
    error('entry schema does not match catalog schema', context: "#{label}.schema") unless
      entry['schema'] == schema['entry_schema']
    enum!(entry['kind'], schema['entry_kinds'], "#{label}.kind")
    identifier!(entry['type'], "#{label}.type")
    expected_type = File.basename(path, '.yaml')
    error("entry type #{entry['type']} does not match filename #{expected_type}", context: "#{label}.type") unless
      entry['type'] == expected_type
    integer!(entry['version'], "#{label}.version", minimum: 1)
    member!(entry['version'], schema['entry_versions'], "#{label}.version")
    enum_array!(entry['system_roles'], schema['system_roles'], "#{label}.system_roles")
    validate_instances(entry['instances'], label)
    validate_interface(entry['interface'], schema, label)
    validate_initiator(entry['initiator'], schema, label) if entry.key?('initiator')
    validate_address(entry['address'], schema, label)
    validate_region(entry['region'], label)
    validate_interrupts(entry['interrupts'], schema, label)
    validate_clocking(entry['clocking'], schema, label)
    validate_implementation(entry['implementation'], schema, label, entry)
    validate_parameters(entry['parameters'], schema, label)
    identifier_array!(entry['dependencies'], "#{label}.dependencies", allow_empty: true)
    identifier_array!(entry['conflicts'], "#{label}.conflicts", allow_empty: true)
    error('dependencies and conflicts overlap', context: label) unless
      (entry['dependencies'] & entry['conflicts']).empty?
    error('entry cannot depend on or conflict with itself', context: label) if
      (entry['dependencies'] + entry['conflicts']).include?(entry['type'])
    entry['implementation_contract'] = SocgenCatalogImplementation.build(entry)
    entry
  end

  def validate_instances(value, label)
    map!(value, "#{label}.instances")
    exact_keys!(value, INSTANCES_KEYS, "#{label}.instances")
    integer!(value['min'], "#{label}.instances.min", minimum: 0)
    integer!(value['max'], "#{label}.instances.max", minimum: 1)
    error('instances.min exceeds instances.max', context: "#{label}.instances") if value['min'] > value['max']
  end

  def validate_interface(value, schema, label)
    path = "#{label}.interface"
    map!(value, path)
    exact_keys!(value, INTERFACE_KEYS, path)
    enum!(value['role'], schema['interface_roles'], "#{path}.role")
    enum_array!(value['protocols'], schema['protocols'], "#{path}.protocols")
    positive_width_array!(value['data_widths'], "#{path}.data_widths")
    nonnegative_width_array!(value['id_widths'], "#{path}.id_widths")
    value['data_widths'].each { |width| member!(width, schema['data_widths'], "#{path}.data_widths") }
    value['id_widths'].each { |width| member!(width, schema['id_widths'], "#{path}.id_widths") }
    member!(value['default_protocol'], value['protocols'], "#{path}.default_protocol")
    member!(value['default_data_width'], value['data_widths'], "#{path}.default_data_width")
    member!(value['default_id_width'], value['id_widths'], "#{path}.default_id_width")
    if value['protocols'].all? { |protocol| %w[apb3 apb4 axi4_lite ahb_lite].include?(protocol) } &&
       value['id_widths'] != [0]
      error('ID-less protocols must declare exactly id_widths: [0]', context: "#{path}.id_widths")
    end
  end

  def validate_initiator(value, schema, label)
    path = "#{label}.initiator"
    map!(value, path)
    exact_keys!(value, INITIATOR_KEYS, path)
    enum!(value['protocol'], schema['protocols'], "#{path}.protocol")
    member!(value['data_width'], schema['data_widths'], "#{path}.data_width")
    member!(value['id_width'], schema['id_widths'], "#{path}.id_width")
    enum!(value['clock_domain'], schema['clock_domains'], "#{path}.clock_domain")
    error('security must be secure or nonsecure', context: "#{path}.security") unless
      %w[secure nonsecure].include?(value['security'])
    error('name_suffix must start with an underscore identifier', context: "#{path}.name_suffix") unless
      value['name_suffix'].to_s.match?(/\A_[a-z][a-z0-9_]*\z/)
    if %w[apb3 apb4 axi4_lite ahb_lite].include?(value['protocol']) && value['id_width'] != 0
      error('ID-less initiator protocol requires id_width: 0', context: "#{path}.id_width")
    end
  end

  def validate_address(value, schema, label)
    path = "#{label}.address"
    map!(value, path)
    exact_keys!(value, ADDRESS_KEYS, path)
    enum!(value['pool'], schema['address_pools'], "#{path}.pool")
    integer!(value['default_size'], "#{path}.default_size", minimum: 1)
    integer!(value['alignment'], "#{path}.alignment", minimum: 1)
    bool!(value['aliases'], "#{path}.aliases")
    bool!(value['discrete_windows'], "#{path}.discrete_windows")
    error('address alignment must be a power of two', context: "#{path}.alignment") unless
      power_of_two?(value['alignment'])
    error('default_size must be aligned to address alignment', context: "#{path}.default_size") unless
      (value['default_size'] % value['alignment']).zero?
  end

  def validate_interrupts(value, schema, label)
    path = "#{label}.interrupts"
    map!(value, path)
    exact_keys!(value, INTERRUPT_KEYS, path)
    integer!(value['count'], "#{path}.count", minimum: 0)
    enum!(value['trigger'], schema['interrupt_triggers'], "#{path}.trigger")
    enum!(value['role'], schema['interrupt_roles'], "#{path}.role")
    bool!(value['optional'], "#{path}.optional")
    if value['count'].zero? && (value['trigger'] != 'none' || value['role'] != 'none')
      error('zero interrupt count requires trigger and role none', context: path)
    end
    if value['count'].positive? && (value['trigger'] == 'none' || value['role'] == 'none')
      error('nonzero interrupt count requires a trigger and role', context: path)
    end
  end

  def validate_region(value, label)
    path = "#{label}.region"
    map!(value, path)
    exact_keys!(value, REGION_KEYS, path)
    error('region.kind must be memory or mmio', context: "#{path}.kind") unless
      %w[memory mmio].include?(value['kind'])
    %w[cacheable executable idempotent].each { |field| bool!(value[field], "#{path}.#{field}") }
    error('MMIO region cannot be cacheable or executable', context: path) if
      value['kind'] == 'mmio' && (value['cacheable'] || value['executable'])
  end

  def validate_clocking(value, schema, label)
    path = "#{label}.clocking"
    map!(value, path)
    exact_keys!(value, CLOCKING_KEYS, path)
    enum_array!(value['allowed_domains'], schema['clock_domains'], "#{path}.allowed_domains")
    enum!(value['target_local_cdc'], schema['cdc_capabilities'], "#{path}.target_local_cdc")
  end

  def validate_providers(value, schema, label)
    path = "#{label}.providers"
    map!(value, path)
    allowed = schema['provider_roles'] + schema['optional_provider_roles']
    unknown_keys!(value, allowed, path)
    missing = schema['provider_roles'] - value.keys
    error("missing required provider roles: #{missing.join(',')}", context: path) unless missing.empty?
    value.each do |role, provider|
      identifier!(provider, "#{path}.#{role}")
      member!(provider, schema.fetch('provider_catalog').fetch(role), "#{path}.#{role}")
    end
  end

  def validate_provider_manifests(value, label)
    path = "#{label}.provider_manifests"
    map!(value, path)
    unknown_keys!(value, %w[rtl simulation fpga], path)
    value.each do |role, manifest|
      error("#{role} manifest must be a repository-relative YAML path", context: path) unless
        manifest.is_a?(String) && !manifest.start_with?('/') && manifest.end_with?('.yaml') &&
        !manifest.split('/').include?('..')
    end
  end

  def validate_implementation(value, schema, label, entry)
    path = "#{label}.implementation"
    map!(value, path)
    exact_keys!(value, IMPLEMENTATION_KEYS, path)
    identifier!(value['software_adapter'], "#{path}.software_adapter")
    member!(value['software_adapter'], schema.dig('provider_catalog', 'software'),
            "#{path}.software_adapter")
    identifier!(value['default_variant'], "#{path}.default_variant")
    validate_binding(value['adapter_contract'], schema, "#{path}.adapter_contract", entry)
    variants = value['variants']
    map!(variants, "#{path}.variants")
    error('implementation variants must not be empty', context: "#{path}.variants") if variants.empty?
    variants.each do |name, variant|
      identifier!(name, "#{path}.variant")
      variant_path = "#{path}.variants.#{name}"
      map!(variant, variant_path)
      exact_keys!(variant, IMPLEMENTATION_VARIANT_KEYS, variant_path)
      providers = variant['providers']
      map!(providers, "#{variant_path}.providers")
      allowed_roles = %w[rtl simulation] + schema.fetch('optional_provider_roles')
      unknown_keys!(providers, allowed_roles, "#{variant_path}.providers")
      missing = %w[rtl simulation] - providers.keys
      error("missing required implementation provider roles: #{missing.join(',')}",
            context: "#{variant_path}.providers") unless missing.empty?
      providers.each do |role, provider|
        identifier!(provider, "#{variant_path}.providers.#{role}")
        member!(provider, schema.dig('provider_catalog', role), "#{variant_path}.providers.#{role}")
      end
      identifier!(variant['source_bundle'], "#{variant_path}.source_bundle")
    end
    error('default implementation is not declared', context: path) unless
      variants.key?(value['default_variant'])
  end

  def validate_parameters(value, schema, label)
    path = "#{label}.parameters"
    map!(value, path)
    value.each do |name, contract|
      identifier!(name, "#{path} key")
      parameter_path = "#{path}.#{name}"
      map!(contract, parameter_path)
      unknown_keys!(contract, PARAMETER_KEYS, parameter_path)
      %w[type default user_visible].each do |required|
        error("missing required field #{required}", context: parameter_path) unless contract.key?(required)
      end
      enum!(contract['type'], schema['parameter_types'], "#{parameter_path}.type")
      bool!(contract['user_visible'], "#{parameter_path}.user_visible")
      validate_parameter_contract(contract, parameter_path)
    end
  end

  def validate_binding(value, schema, path, entry)
    map!(value, path)
    exact_keys!(value, BINDING_KEYS, path)
    identifier!(value['provider_class'], "#{path}.provider_class")
    enum!(value['composition'], %w[basic extended], "#{path}.composition")
    identifier!(value['adapter'], "#{path}.adapter")
    member!(value['adapter'], schema['provider_adapters'], "#{path}.adapter")
    integer!(value['abi'], "#{path}.abi", minimum: 1)
    validate_named_records(value['bus_endpoints'], BUS_ENDPOINT_KEYS, "#{path}.bus_endpoints") do |record, record_path|
      enum!(record['role'], %w[target initiator], "#{record_path}.role")
    end
    identifier_array!(value['clock_roles'], "#{path}.clock_roles")
    identifier_array!(value['reset_roles'], "#{path}.reset_roles")
    validate_role_defaults(value['clock_defaults'], value['clock_roles'], schema, "#{path}.clock_defaults")
    validate_role_defaults(value['reset_defaults'], value['reset_roles'], schema, "#{path}.reset_defaults")
    validate_named_records(value['interrupt_outputs'], INTERRUPT_OUTPUT_KEYS,
                           "#{path}.interrupt_outputs", allow_empty: true) do |record, record_path|
      enum!(record['trigger'], schema['interrupt_triggers'], "#{record_path}.trigger")
      enum!(record['role'], schema['interrupt_roles'], "#{record_path}.role")
    end
    validate_named_records(value['external_ports'], EXTERNAL_PORT_KEYS,
                           "#{path}.external_ports", allow_empty: true) do |record, record_path|
      enum!(record['direction'], %w[input output inout], "#{record_path}.direction")
      integer!(record['width'], "#{record_path}.width", minimum: 1)
    end
    validate_default_connections(value['default_connections'], "#{path}.default_connections")
    outputs = value['interrupt_outputs']
    error('binding interrupt output count does not match interrupts.count', context: path) unless
      outputs.length == entry.dig('interrupts', 'count')
    error('binding interrupt role does not match interrupts.role', context: path) unless
      outputs.all? { |output| output['role'] == entry.dig('interrupts', 'role') }
    roles = value['bus_endpoints'].map { |endpoint| endpoint['role'] }
    error('binding must contain exactly one target endpoint', context: path) unless roles.count('target') == 1
    expected_initiators = entry.key?('initiator') ? 1 : 0
    error('binding initiator endpoint count does not match initiator contract', context: path) unless
      roles.count('initiator') == expected_initiators
  end

  def validate_role_defaults(value, roles, schema, path)
    map!(value, path)
    exact_keys!(value, roles, path)
    value.each do |role, domain|
      identifier!(role, "#{path} key")
      identifier!(domain, "#{path}.#{role}")
      next if domain == 'instance' || schema.fetch('clock_domains').include?(domain)
      error("unsupported default domain #{domain}", context: "#{path}.#{role}")
    end
  end

  def validate_default_connections(value, path)
    error('value must be an array', context: path) unless value.is_a?(Array)
    values = value.each_with_index.map do |record, index|
      record_path = "#{path}[#{index}]"
      map!(record, record_path)
      exact_keys!(record, DEFAULT_CONNECTION_KEYS, record_path)
      %w[kind from to_type to].each { |field| identifier!(record[field], "#{record_path}.#{field}") }
      error("unsupported sideband kind #{record['kind']}", context: "#{record_path}.kind") unless
        %w[dma_request].include?(record['kind'])
      record.values_at('kind', 'from', 'to_type', 'to')
    end
    error('default connections contain duplicates', context: path) unless values.uniq.length == values.length
  end

  def validate_named_records(value, keys, path, allow_empty: false)
    error('value must be an array', context: path) unless value.is_a?(Array)
    error('array must not be empty', context: path) if value.empty? && !allow_empty
    names = value.each_with_index.map do |record, index|
      record_path = "#{path}[#{index}]"
      map!(record, record_path)
      exact_keys!(record, keys, record_path)
      identifier!(record['name'], "#{record_path}.name")
      yield(record, record_path)
      record['name']
    end
    error('record names contain duplicates', context: path) unless names.uniq.length == names.length
  end

  def validate_parameter_contract(contract, path)
    case contract['type']
    when 'bool'
      exact_keys!(contract, %w[type default user_visible], path)
      bool!(contract['default'], "#{path}.default")
    when 'integer'
      exact_keys!(contract, %w[type default min max user_visible], path)
      %w[default min max].each { |field| integer!(contract[field], "#{path}.#{field}") }
      error('integer min exceeds max', context: path) if contract['min'] > contract['max']
      error('integer default is outside min/max', context: "#{path}.default") unless
        contract['default'].between?(contract['min'], contract['max'])
    when 'enum'
      exact_keys!(contract, %w[type default values user_visible], path)
      values = contract['values']
      error('enum values must be a non-empty array', context: "#{path}.values") unless
        values.is_a?(Array) && !values.empty?
      error('enum values contain duplicates', context: "#{path}.values") unless values.uniq.length == values.length
      member!(contract['default'], values, "#{path}.default")
    end
  end

  def validate_references(entries)
    entries.each do |type, entry|
      entry['dependencies'].each do |dependency|
        error("catalog type #{type} has unknown dependency #{dependency}", context: type) unless entries.key?(dependency)
      end
      entry['conflicts'].each do |conflict|
        error("catalog type #{type} has unknown conflict #{conflict}", context: type) unless entries.key?(conflict)
      end
      entry.dig('implementation_contract', 'adapter_contract', 'default_connections').each do |connection|
        peer_type = connection.fetch('to_type')
        error("catalog type #{type} has unknown connection peer #{peer_type}", context: type) unless
          entries.key?(peer_type)
      end
    end
  end

  def load_yaml(path, label)
    value = YAML.safe_load(File.read(path), permitted_classes: [], aliases: false)
    error("#{label} is empty", context: path) if value.nil?
    value
  rescue Psych::Exception => e
    error("#{label} YAML is invalid: #{e.message}", context: path)
  end

  def map!(value, path)
    error('value must be a map', context: path) unless value.is_a?(Hash)
  end

  def exact_keys!(value, expected, path)
    unknown_keys!(value, expected, path)
    missing = expected - value.keys
    error("missing required fields: #{missing.join(',')}", context: path) unless missing.empty?
  end

  def unknown_keys!(value, allowed, path)
    unknown = value.keys - allowed
    error("unknown fields: #{unknown.join(',')}", context: path) unless unknown.empty?
  end

  def identifier!(value, path)
    error('value must be a lowercase identifier', context: path) unless value.is_a?(String) && value.match?(IDENTIFIER)
  end

  def identifier_array!(value, path, allow_empty: false)
    error('value must be an array', context: path) unless value.is_a?(Array)
    error('array must not be empty', context: path) if value.empty? && !allow_empty
    value.each { |element| identifier!(element, path) }
    error('array contains duplicates', context: path) unless value.uniq.length == value.length
  end

  def enum_array!(value, allowed, path)
    error('value must be a non-empty array', context: path) unless value.is_a?(Array) && !value.empty?
    value.each { |element| enum!(element, allowed, path) }
    error('array contains duplicates', context: path) unless value.uniq.length == value.length
  end

  def positive_width_array!(value, path)
    error('value must be a non-empty array', context: path) unless value.is_a?(Array) && !value.empty?
    value.each { |width| integer!(width, path, minimum: 1) }
    error('widths must be powers of two', context: path) unless value.all? { |width| power_of_two?(width) }
    error('array contains duplicates', context: path) unless value.uniq.length == value.length
  end

  def nonnegative_width_array!(value, path)
    error('value must be a non-empty array', context: path) unless value.is_a?(Array) && !value.empty?
    value.each { |width| integer!(width, path, minimum: 0) }
    error('array contains duplicates', context: path) unless value.uniq.length == value.length
  end

  def positive_integer_array!(value, path)
    error('value must be a non-empty array', context: path) unless value.is_a?(Array) && !value.empty?
    value.each { |item| integer!(item, path, minimum: 1) }
    error('array contains duplicates', context: path) unless value.uniq.length == value.length
  end

  def integer!(value, path, minimum: nil)
    error('value must be an integer', context: path) unless value.is_a?(Integer)
    error("value must be >= #{minimum}", context: path) if minimum && value < minimum
  end

  def bool!(value, path)
    error('value must be boolean', context: path) unless value == true || value == false
  end

  def enum!(value, allowed, path)
    error("unsupported value #{value.inspect}", context: path) unless allowed.include?(value)
  end

  def member!(value, allowed, path)
    error("default value #{value.inspect} is not supported", context: path) unless allowed.include?(value)
  end

  def power_of_two?(value)
    value.positive? && (value & (value - 1)).zero?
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

  def error(message, context: nil)
    raise SocgenDiagnostics::Error.new(
      message,
      code: 'SOCGEN-E422',
      context: context,
      hint: 'fix the versioned IP Catalog entry; unknown or unsupported capabilities are not accepted'
    )
  end
end
