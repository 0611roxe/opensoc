# frozen_string_literal: true

require 'csv'
require 'digest'
require 'json'
require 'yaml'
require_relative '../diagnostics'
require_relative 'resolved_ir'

# Captures the generated SoC semantics that must remain stable while the
# compiler pipeline is restructured. Hash key order and host paths are not
# semantic; array order, file-list order and contract text are semantic.
module SocgenSemanticFingerprint
  SCHEMA = 1
  STRUCTURED_FILES = %w[
    allocation_lock.yaml
    generated/build_contract.yaml
    generated/fabric_budget.yaml
    generated/simulation_contract.yaml
    generated/soc_address_map.json
    generated/soc_clock_reset_map.json
    generated/soc_irq_map.json
    generated/soc_manifest.json
    generated/soc_provider_manifest.json
  ].freeze
  RAW_PATTERNS = %w[
    generated/*.dtsi
    generated/*.h
    generated/*.ld
    generated/*.ldh
    generated/*_ocn_cfg.c
    generated/socgen_devices.c
    generated/socgen_test_registry.c
    generated/*_control_binding_contract.sv
    generated/*_target_instance_contract.sv
    generated/*_target_port_contract.sv
    generated/*_wiring_contract.sv
  ].freeze
  JSON_PATTERNS = %w[
    generated/*_connection_report.json
    generated/*_provider_fragments.json
  ].freeze
  CSV_PATTERN = 'generated/*.csv'

  module_function

  def capture(archive, repository_root: File.expand_path('../../../..', __dir__))
    archive = File.realpath(archive)
    repository_root = File.realpath(repository_root)
    ir_path = File.join(archive, 'resolved_ir.yaml')
    error("generated archive is missing resolved_ir.yaml: #{archive}") unless File.file?(ir_path)
    ir = SocgenResolvedIR.load(ir_path)
    document = {
      'fingerprint_schema' => SCHEMA,
      'config' => ir.fetch('config'),
      'resolved_ir' => ir,
      'structured_contracts' => structured_contracts(archive),
      'csv_contracts' => csv_contracts(archive),
      'raw_contracts' => raw_contracts(archive),
      'filelists' => ir.fetch('filelists')
    }
    canonical = canonicalize(normalize_paths(document, archive, repository_root))
    canonical['sha256'] = digest(canonical)
    deep_freeze(canonical)
  rescue SocgenResolvedIR::Error => exception
    error("cannot load resolved IR: #{exception.message}")
  rescue Errno::ENOENT => exception
    error("generated archive changed while fingerprinting: #{exception.message}")
  rescue JSON::ParserError, Psych::Exception, CSV::MalformedCSVError => exception
    error("generated contract is malformed: #{exception.message.lines.first.strip}")
  end

  def compare(left, right, max_differences: 32)
    left_document = left.is_a?(String) ? capture(left) : canonicalize(left)
    right_document = right.is_a?(String) ? capture(right) : canonicalize(right)
    differences = []
    walk_difference(left_document, right_document, '$', differences, max_differences)
    result = {
      'comparison_schema' => 1,
      'equivalent' => differences.empty?,
      'left_sha256' => fingerprint_of(left_document),
      'right_sha256' => fingerprint_of(right_document),
      'differences' => differences
    }
    deep_freeze(canonicalize(result))
  end

  def assert_equivalent!(left, right)
    result = compare(left, right)
    return result if result.fetch('equivalent')

    first = result.fetch('differences').first
    error("generated semantics differ at #{first.fetch('path')}: #{first.fetch('kind')}")
  end

  def dump(document)
    JSON.pretty_generate(canonicalize(document)) + "\n"
  end

  def structured_contracts(archive)
    paths = STRUCTURED_FILES + JSON_PATTERNS.flat_map { |pattern| relative_glob(archive, pattern) }
    paths.uniq.sort.to_h do |relative|
      path = File.join(archive, relative)
      next [relative, nil] unless File.file?(path)

      value = if File.extname(path) == '.json'
                JSON.parse(File.read(path))
              else
                YAML.safe_load(File.read(path), permitted_classes: [], aliases: false)
              end
      [relative, value]
    end.reject { |_path, value| value.nil? }
  end

  def csv_contracts(archive)
    relative_glob(archive, CSV_PATTERN).to_h do |relative|
      [relative, CSV.parse(File.read(File.join(archive, relative)), headers: false)]
    end
  end

  def raw_contracts(archive)
    RAW_PATTERNS.flat_map { |pattern| relative_glob(archive, pattern) }.uniq.sort.to_h do |relative|
      text = File.read(File.join(archive, relative), mode: 'rb').gsub("\r\n", "\n")
      [relative, text]
    end
  end

  def relative_glob(archive, pattern)
    Dir.glob(File.join(archive, pattern)).select { |path| File.file?(path) }.sort.map do |path|
      path.delete_prefix("#{archive}/")
    end
  end

  def normalize_paths(value, archive, repository_root)
    case value
    when Hash
      value.to_h { |key, child| [key.to_s, normalize_paths(child, archive, repository_root)] }
    when Array
      value.map { |child| normalize_paths(child, archive, repository_root) }
    when String
      value.gsub(archive, '<archive>').gsub(repository_root, '<repo>')
    else
      value
    end
  end

  def canonicalize(value)
    case value
    when Hash
      value.keys.map(&:to_s).sort.to_h do |key|
        source_key = value.key?(key) ? key : value.keys.find { |candidate| candidate.to_s == key }
        [key, canonicalize(value.fetch(source_key))]
      end
    when Array
      value.map { |child| canonicalize(child) }
    else
      value
    end
  end

  def walk_difference(left, right, path, differences, limit)
    return if differences.length >= limit || left == right
    unless left.class == right.class
      differences << difference(path, 'type', left.class.name, right.class.name)
      return
    end
    case left
    when Hash
      (left.keys | right.keys).sort.each do |key|
        break if differences.length >= limit
        unless left.key?(key)
          differences << difference("#{path}.#{key}", 'missing_left', nil, right[key])
          next
        end
        unless right.key?(key)
          differences << difference("#{path}.#{key}", 'missing_right', left[key], nil)
          next
        end
        walk_difference(left[key], right[key], "#{path}.#{key}", differences, limit)
      end
    when Array
      if left.length != right.length
        differences << difference(path, 'length', left.length, right.length)
        return
      end
      left.each_index do |index|
        break if differences.length >= limit
        walk_difference(left[index], right[index], "#{path}[#{index}]", differences, limit)
      end
    else
      differences << difference(path, 'value', left, right)
    end
  end

  def difference(path, kind, left, right)
    { 'path' => path, 'kind' => kind, 'left' => preview(left), 'right' => preview(right) }
  end

  def preview(value)
    encoded = value.is_a?(String) ? value : JSON.generate(canonicalize(value))
    encoded.length > 240 ? "#{encoded[0, 237]}..." : encoded
  rescue JSON::GeneratorError
    value.to_s[0, 240]
  end

  def fingerprint_of(document)
    document.is_a?(Hash) && document['sha256'].to_s.match?(/\A[0-9a-f]{64}\z/) ?
      document['sha256'] : digest(document)
  end

  def digest(document)
    payload = document.is_a?(Hash) ? document.reject { |key, _value| key.to_s == 'sha256' } : document
    Digest::SHA256.hexdigest(JSON.generate(canonicalize(payload)))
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
      message, code: 'SOCGEN-E429', context: 'generated semantic equivalence',
      hint: 'inspect the semantic comparison report before accepting a generator pipeline change'
    )
  end
end
