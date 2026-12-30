# frozen_string_literal: true

require 'pathname'
require 'yaml'
require_relative 'catalog_implementation'
require_relative '../diagnostics'

# Versioned indirection between a Catalog implementation and an existing IP
# manifest. This is the only place that maps a stable bundle ID to source order.
module SocgenSourceBundleLoader
  TOP_KEYS = %w[schema kind bundles].freeze
  BUNDLE_KEYS = %w[manifest].freeze
  IDENTIFIER = /\A[a-z][a-z0-9_]*\z/

  module_function

  def load(path, root:)
    document = YAML.safe_load(File.read(path), permitted_classes: [], aliases: false)
    fail_bundle('source bundle catalog must be a map', path) unless document.is_a?(Hash)
    exact_keys!(document, TOP_KEYS, path)
    fail_bundle('unsupported source bundle schema', path) unless document['schema'] == 1
    fail_bundle('invalid source bundle catalog kind', path) unless
      document['kind'] == 'socgen_source_bundle_catalog'
    bundles = document['bundles']
    fail_bundle('source bundle catalog must contain bundles', path) unless
      bundles.is_a?(Hash) && !bundles.empty?
    normalized = bundles.keys.sort.to_h do |name|
      identifier!(name, "source bundle #{name}")
      bundle = bundles.fetch(name)
      fail_bundle("source bundle #{name} must be a map", path) unless bundle.is_a?(Hash)
      exact_keys!(bundle, BUNDLE_KEYS, "source bundle #{name}")
      manifest = bundle['manifest']
      if manifest
        fail_bundle("source bundle #{name} manifest must be a repository-relative YAML path", path) unless
          manifest.is_a?(String) && manifest.end_with?('.yaml') && !manifest.start_with?('/') &&
          !manifest.split('/').include?('..')
        full = File.expand_path(manifest, root)
        fail_bundle("source bundle #{name} manifest escapes repository", path) unless
          full.start_with?("#{File.realpath(root)}#{File::SEPARATOR}")
        fail_bundle("source bundle #{name} manifest does not exist: #{manifest}", path) unless File.file?(full)
      end
      [name, { 'manifest' => manifest }]
    end
    deep_freeze(
      'schema' => document.fetch('schema'), 'kind' => document.fetch('kind'),
      'source' => File.realpath(path), 'bundles' => normalized
    )
  rescue Errno::ENOENT, Errno::EACCES => error
    fail_bundle("source bundle catalog cannot be read: #{error.message}", path)
  rescue Psych::Exception => error
    fail_bundle("invalid source bundle YAML: #{error.message}", path)
  end

  def validate_catalog!(entries, catalog)
    bundles = catalog.fetch('bundles')
    used = []
    entries.each do |type, entry|
      implementation = SocgenCatalogImplementation.contract(entry)
      implementation.fetch('variants').each do |name, variant|
        bundle_name = variant.fetch('source_bundle')
        used << bundle_name
        fail_bundle("Catalog #{type} variant #{name} references unknown source bundle #{bundle_name}", type) unless
          bundles.key?(bundle_name)
      end
    end
    missing = used.uniq - bundles.keys
    fail_bundle("Catalog references unknown source bundles: #{missing.join(',')}", 'Catalog') unless missing.empty?
    true
  end

  def manifest(catalog, name)
    bundle = catalog.fetch('bundles')[name]
    fail_bundle("unknown source bundle #{name}", 'source bundle selection') unless bundle
    bundle.fetch('manifest')
  end

  def exact_keys!(value, allowed, label)
    unknown = value.keys - allowed
    missing = allowed - value.keys
    fail_bundle("#{label} has unknown fields: #{unknown.join(',')}", label) unless unknown.empty?
    fail_bundle("#{label} is missing fields: #{missing.join(',')}", label) unless missing.empty?
  end

  def identifier!(value, label)
    fail_bundle("#{label} must be a lowercase identifier", label) unless
      value.is_a?(String) && value.match?(IDENTIFIER)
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

  def fail_bundle(message, context)
    raise SocgenDiagnostics::Error.new(
      message, code: 'SOCGEN-E422', context: context,
      hint: 'register a stable source bundle and preserve its manifest compile order'
    )
  end
end
