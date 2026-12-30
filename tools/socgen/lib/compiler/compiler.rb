# frozen_string_literal: true

require 'optparse'
require 'pathname'
require 'yaml'
require 'digest'
require_relative 'config_loader'
require_relative '../diagnostics'
require_relative '../artifacts/publish'
require_relative '../project/project_resolver'
require_relative '../planning/management_planner'
require_relative '../planning/performance_planner'
require_relative 'schema_validator'
require_relative 'semantic_validator'
require_relative 'soc_ir'
require_relative '../planning/topology_planner'

# Explicit, immutable front stages of the SoC compiler. Later planning and
# emission stages are migrated behind this boundary incrementally; callers no
# longer own argument parsing, config loading or top-level schema validation.
module SocgenCompiler
  class Request
    FIELDS = %i[config project allocation_lock out check verify resolve_profile].freeze
    attr_reader(*FIELDS)

    def initialize(**values)
      unknown = values.keys - FIELDS
      raise ArgumentError, "unknown compiler request fields: #{unknown.join(',')}" unless unknown.empty?
      FIELDS.each { |field| instance_variable_set("@#{field}", values.fetch(field)) }
      freeze
    end

    def to_h
      FIELDS.to_h { |field| [field, public_send(field)] }.freeze
    end
  end

  class LoadedInput
    attr_reader :request, :config_path, :config, :config_sources, :generator_profile,
                :input_kind, :project_resolution

    def initialize(request:, config_path:, config:, config_sources:, generator_profile:,
                   input_kind:, project_resolution: nil)
      @request = request
      @config_path = config_path.freeze
      @config = SocgenCompiler.deep_freeze(config)
      @config_sources = SocgenCompiler.deep_freeze(config_sources)
      @generator_profile = generator_profile.freeze
      @input_kind = input_kind.to_s.freeze
      @project_resolution = project_resolution
      freeze
    end
  end

  class ValidatedInput
    attr_reader :loaded, :schema, :config_name, :backend

    def initialize(loaded:, schema:, config_name:, backend:)
      @loaded = loaded
      @schema = schema
      @config_name = config_name.freeze
      @backend = backend.freeze
      freeze
    end

    def request = loaded.request
    def config_path = loaded.config_path
    def config = loaded.config
    def config_sources = loaded.config_sources
    def generator_profile = loaded.generator_profile
    def input_kind = loaded.input_kind
    def project_resolution = loaded.project_resolution
  end

  class ResolvedModel
    attr_reader :input, :normalized

    def initialize(input:, normalized:)
      @input = input
      @normalized = SocgenCompiler.deep_freeze(normalized)
      expected_schema = input.input_kind == 'project_spec' ? 2 : 1
      SocgenCompiler.error('resolved model input schema mismatch', 'SOCGEN-E103') unless
        @normalized.fetch('schema') == expected_schema
      if input.input_kind == 'project_spec'
        resolution = input.project_resolution
        SocgenCompiler.error('schema-2 resolved model lacks ProjectResolution', 'SOCGEN-E103') unless
          resolution.is_a?(Hash)
        SocgenCompiler.error('schema-2 resolved model differs from ProjectResolution', 'SOCGEN-E103') unless
          @normalized.fetch('name') == resolution.dig('model', 'name') &&
          @normalized.fetch('project_resolution') == resolution.dig('model', 'project_resolution')
      end
      freeze
    end

    def input_kind = input.input_kind
    def project_resolution = input.project_resolution
  end

  class PlanningResult
    attr_reader :model, :fabric_plan

    def initialize(model:, fabric_plan: nil)
      SocgenCompiler.error('planning requires a ResolvedModel', 'SOCGEN-E103') unless
        model.is_a?(ResolvedModel)
      @model = model
      @fabric_plan = fabric_plan && SocgenCompiler.deep_freeze(fabric_plan)
      freeze
    end
  end

  class StageResult
    attr_reader :stage, :payload

    def initialize(stage:, payload:)
      @stage = stage.to_s.freeze
      SocgenCompiler.error('compiler stage name must be non-empty', 'SOCGEN-E103') if @stage.empty?
      @payload = SocgenCompiler.deep_freeze(payload)
      freeze
    end
  end

  class VerificationResult
    attr_reader :config, :outputs, :sources

    def initialize(config:, outputs:, sources:)
      @config = config.to_s.freeze
      @outputs = Integer(outputs)
      @sources = Integer(sources)
      freeze
    end
  end

  module RequestStage
    module_function

    def call(argv, root:, cwd: Dir.pwd)
      values = {
        config: nil, project: nil, allocation_lock: nil,
        out: nil, check: false, verify: nil, resolve_profile: false
      }
      parser = OptionParser.new do |option|
        option.banner = 'usage: socgen.rb [--config FILE | --project FILE [--allocation-lock FILE]] ' \
                        '[--out DIR] [--check] [--resolve-profile]'
        option.on('-c', '--config FILE') { |value| values[:config] = value }
        option.on('--project FILE') { |value| values[:project] = value }
        option.on('--allocation-lock FILE', '--lock FILE') { |value| values[:allocation_lock] = value }
        option.on('-o', '--out DIR') { |value| values[:out] = value }
        option.on('--check') { values[:check] = true }
        option.on('--verify DIR') { |value| values[:verify] = value }
        option.on('--resolve-profile') { values[:resolve_profile] = true }
      end
      arguments = argv.dup
      parser.parse!(arguments)
      SocgenCompiler.error("unexpected arguments: #{arguments.join(' ')}", 'SOCGEN-E103') unless arguments.empty?
      SocgenCompiler.error('--config and --project are mutually exclusive', 'SOCGEN-E103') if
        values[:config] && values[:project]
      SocgenCompiler.error('--allocation-lock requires --project', 'SOCGEN-E103') if
        values[:allocation_lock] && !values[:project]
      values[:config] ||= File.join(root, 'soc', 'configs', 'typed_demo.yaml') unless values[:project]
      values[:config] = File.expand_path(values.fetch(:config), cwd) if values[:config]
      values[:project] = File.expand_path(values.fetch(:project), cwd) if values[:project]
      values[:allocation_lock] = File.expand_path(values.fetch(:allocation_lock), cwd) if values[:allocation_lock]
      values[:out] = File.expand_path(values.fetch(:out), cwd) if values[:out]
      values[:verify] = File.expand_path(values.fetch(:verify), cwd) if values[:verify]
      Request.new(**values)
    end
  end

  module LoadStage
    module_function

    def call(request, root:)
      SocgenCompiler.error('load stage cannot run for a verify-only request', 'SOCGEN-E103') if request.verify
      adapter = request.project ? ProjectSpecAdapter : FabricConfigAdapter
      adapted = adapter.call(request, root: root)
      LoadedInput.new(
        request: request, config_path: adapted.fetch(:config_path), config: adapted.fetch(:config),
        config_sources: adapted.fetch(:config_sources), generator_profile: adapted.fetch(:generator_profile),
        input_kind: adapted.fetch(:input_kind), project_resolution: adapted[:project_resolution]
      )
    end

    def relative_source(path, root)
      relative = Pathname.new(path).relative_path_from(Pathname.new(root)).to_s.tr('\\', '/')
      SocgenCompiler.error("configuration source escapes repository: #{path}", 'SOCGEN-E102') if
        relative == '..' || relative.start_with?('../')
      SocgenCompiler.error("configuration source path is invalid: #{relative}", 'SOCGEN-E102') if
        relative.empty? || relative.start_with?('/') || relative.split('/').include?('..')
      relative
    end
  end

  module FabricConfigAdapter
    module_function

    def call(request, root:)
      path = request.config
      SocgenCompiler.error("configuration not found: #{path}", 'SOCGEN-E101') unless File.file?(path)
      config, sources = SocgenConfigLoader.load(path, root: root)
      profile = config.dig('project_resolution', 'project_schema') == 2 ?
        'project' : 'fabric_component'
      {
        config_path: path, config: config,
        config_sources: sources.map { |source| LoadStage.relative_source(source, root) }.uniq,
        generator_profile: profile, input_kind: 'fabric_config', project_resolution: nil
      }
    end
  end

  module ProjectSpecAdapter
    module_function

    def call(request, root:)
      path = request.project
      SocgenCompiler.error("project does not exist: #{path}", 'SOCGEN-E101') unless File.file?(path)
      if request.allocation_lock && !File.file?(request.allocation_lock)
        SocgenCompiler.error("allocation lock does not exist: #{request.allocation_lock}", 'SOCGEN-E101')
      end
      resolution = SocgenProjectResolver.resolve(
        project_path: path, root: root, previous_lock_path: request.allocation_lock
      )
      resolution = canonical_project_resolution(resolution, path, root)
      sources = resolution.fetch('sources').dup
      sources << LoadStage.relative_source(request.allocation_lock, root) if request.allocation_lock
      {
        config_path: path, config: resolution.fetch('model'),
        config_sources: sources.uniq.sort, generator_profile: 'project',
        input_kind: 'project_spec', project_resolution: resolution
      }
    end

    def canonical_project_resolution(resolution, path, root)
      document = Marshal.load(Marshal.dump(resolution))
      source = LoadStage.relative_source(path, root)
      document['sources'] = document.fetch('sources').map do |entry|
        entry == source ? 'project.yaml' : entry
      end.uniq.sort
      allocation = document.fetch('allocation_lock')
      allocation['project'] = 'project.yaml'
      allocation['project_sha256'] = Digest::SHA256.file(path).hexdigest
      allocation_digest = Digest::SHA256.hexdigest(YAML.dump(allocation))
      %w[model config].each do |field|
        provenance = document.fetch(field).fetch('project_resolution')
        provenance['project'] = 'project.yaml'
        provenance['allocation_sha256'] = allocation_digest
      end
      SocgenProjectResolution.build(document)
    end
  end

  module ValidateStage
    module_function

    def call(loaded)
      expected_schemas = loaded.input_kind == 'project_spec' ? [2] : [1]
      top = SocgenSchemaValidator.validate_top_level(loaded.config, schemas: expected_schemas)
      ValidatedInput.new(
        loaded: loaded, schema: top.fetch(:schema),
        config_name: top.fetch(:name), backend: top.fetch(:backend)
      )
    end
  end

  module PlanStage
    module_function

    def call(model:, adapter_catalog:, runtime_iterations:, typed_runtime:, runtime_profile:)
      SocgenCompiler.error('PlanStage requires a ResolvedModel', 'SOCGEN-E103') unless
        model.is_a?(ResolvedModel)
      plan = SocgenTopologyPlanner.plan(
        normalized: model.normalized, adapter_catalog: adapter_catalog,
        runtime_iterations: runtime_iterations, typed_runtime: typed_runtime,
        runtime_profile: runtime_profile
      )
      PlanningResult.new(model: model, fabric_plan: plan)
    end
  end

  module ResolveStage
    module_function

    def call(normalized, input:)
      resolved = string_key_copy(normalized)
      SocgenSemanticValidator.validate!(resolved)
      resolved['performance_contract'] = SocgenPerformancePlanner.plan(resolved)
      resolved['features']['runtime_config'] = SocgenManagementPlanner.plan(resolved)
      ResolvedModel.new(input: input, normalized: resolved)
    rescue SocgenSemanticValidator::Error => exception
      error("semantic validation failed: #{exception.message}", 'SOCGEN-E210')
    rescue SocgenPerformancePlanner::Error => exception
      error("performance planning failed: #{exception.message}", 'SOCGEN-E430')
    rescue SocgenManagementPlanner::Error => exception
      error("management planning failed: #{exception.message}", 'SOCGEN-E440')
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

    def error(message, code)
      raise SocgenDiagnostics::Error.new(
        message, code: code, context: 'compiler resolve stage',
        hint: 'fix the normalized topology or its performance and management contracts'
      )
    end
  end

  module IrBuildStage
    module_function

    def call(planning:)
      SocgenCompiler.error('IrBuildStage requires a PlanningResult', 'SOCGEN-E103') unless
        planning.is_a?(PlanningResult)
      model = planning.model
      if model.input_kind == 'project_spec'
        SocgenIR.build_from_project_resolution(
          resolution: model.project_resolution,
          resolved_model: model.normalized,
          fabric_plan: planning.fabric_plan
        )
      else
        SocgenIR.build(normalized: model.normalized, fabric_plan: planning.fabric_plan)
      end
    end
  end

  module BindStage
    module_function

    def call(ir)
      SocgenCompiler.error('BindStage requires a binding block', 'SOCGEN-E103') unless block_given?
      SocgenCompiler.require_resolved_ir!(ir, stage: 'BindStage')
      StageResult.new(stage: 'bind', payload: yield(ir))
    end
  end

  module EmitStage
    module_function

    def call(name, ir)
      SocgenCompiler.error('EmitStage requires an emitter block', 'SOCGEN-E103') unless block_given?
      SocgenCompiler.require_resolved_ir!(ir, stage: "EmitStage(#{name})")
      StageResult.new(stage: "emit:#{name}", payload: yield(ir))
    end
  end

  module PublishStage
    module_function

    def prepare(path)
      SocgenPipelinePublish.prepare_candidate(path)
    end

    def write(path, contents, mode: nil)
      SocgenPipelinePublish.write_candidate(path, contents, mode: mode)
    end
  end

  module VerifyStage
    module_function

    def call(request, root:, component_resolver:, generator_digest:, sha256:)
      SocgenCompiler.error('VerifyStage requires a verify-only Request', 'SOCGEN-E103') unless
        request.is_a?(Request) && request.verify
      directory = request.verify
      lock_path = File.join(directory, 'lock.yaml')
      SocgenCompiler.error("lock file does not exist: #{lock_path}", 'SOCGEN-E100') unless
        File.file?(lock_path)
      lock = YAML.safe_load(File.read(lock_path), permitted_classes: [], aliases: false)
      require_hash(lock, 'lock')
      SocgenCompiler.error('lock schema is unsupported', 'SOCGEN-E100') unless
        integer(lock['lock_schema'], 'lock_schema') == 1
      SocgenCompiler.error('lock config is missing', 'SOCGEN-E100') if lock['config'].to_s.empty?
      profile = lock.fetch('generator_profile', 'fabric_component')
      components = component_resolver.call(profile)
      locked_components = require_hash(lock['generator_sources'], 'lock.generator_sources')
      SocgenCompiler.error('lock generator source set does not match its profile', 'SOCGEN-E100') unless
        locked_components.keys.sort == components.sort
      SocgenCompiler.error('lock generator hash does not match current generator', 'SOCGEN-E100') unless
        lock['generator_sha256'] == generator_digest.call(components)

      sources = require_hash(lock['sources'], 'lock.sources')
      sources.each do |path, expected|
        source = if lock['input_kind'] == 'project_spec' && %w[project.yaml allocation_lock.yaml].include?(path)
                   File.join(directory, path)
                 else
                   File.join(root, relative_path(path))
                 end
        SocgenCompiler.error("locked source does not exist: #{path}", 'SOCGEN-E100') unless File.file?(source)
        SocgenCompiler.error("source checksum mismatch: #{path}", 'SOCGEN-E100') unless
          sha256.call(source) == expected
      end
      outputs = require_hash(lock['outputs'], 'lock.outputs')
      outputs.each do |path, expected|
        output = File.join(directory, relative_path(path))
        SocgenCompiler.error("generated output does not exist: #{path}", 'SOCGEN-E100') unless File.file?(output)
        SocgenCompiler.error("generated output checksum mismatch: #{path}", 'SOCGEN-E100') unless
          sha256.call(output) == expected
      end
      contract_path = File.join(directory, 'generated/build_contract.yaml')
      if outputs.key?('generated/build_contract.yaml')
        contract = YAML.safe_load_file(contract_path, permitted_classes: [], aliases: false)
        SocgenSoftwareDependencies.verify_contract!(root: root, contract: contract) if contract['project_schema'] == 2
      end
      VerificationResult.new(config: lock.fetch('config'), outputs: outputs.length, sources: sources.length)
    rescue Psych::Exception => exception
      SocgenCompiler.error("lock YAML is invalid: #{exception.message.lines.first.strip}", 'SOCGEN-E100')
    end

    def require_hash(value, label)
      SocgenCompiler.error("#{label} must be a map", 'SOCGEN-E100') unless value.is_a?(Hash)
      value
    end

    def integer(value, label)
      return value if value.is_a?(Integer)
      Integer(value.to_s, 0)
    rescue ArgumentError, TypeError
      SocgenCompiler.error("#{label} must be an integer", 'SOCGEN-E100')
    end

    def relative_path(path)
      value = path.to_s
      SocgenCompiler.error("path must be repository-relative: #{value}", 'SOCGEN-E100') if
        value.empty? || value.start_with?('/')
      SocgenCompiler.error("path escapes repository: #{value}", 'SOCGEN-E100') if
        value.split('/').include?('..')
      value
    end
  end

  module_function

  def prepare(argv, root:, cwd: Dir.pwd)
    request = RequestStage.call(argv, root: root, cwd: cwd)
    return request if request.verify

    ValidateStage.call(LoadStage.call(request, root: root))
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

  def require_resolved_ir!(ir, stage:)
    error("#{stage} requires an immutable ResolvedIR v2", 'SOCGEN-E103') unless
      ir.is_a?(Hash) && ir.frozen?
    SocgenResolvedIR.validate!(ir)
    ir
  rescue SocgenResolvedIR::Error => exception
    error("#{stage} requires a valid ResolvedIR v2: #{exception.message}", 'SOCGEN-E103')
  end

  def error(message, code)
    raise SocgenDiagnostics::Error.new(
      message, code: code, context: 'compiler input pipeline',
      hint: 'fix the command line or configuration before planning the SoC'
    )
  end
end
