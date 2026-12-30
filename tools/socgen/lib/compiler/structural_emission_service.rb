# frozen_string_literal: true

require_relative 'compiler'
require_relative '../diagnostics'
require_relative 'resolved_ir'
require_relative '../emitters/typed_chain_emitter'
require_relative '../emitters/composition_emitter'
require_relative '../emitters/contract_emitter'
require_relative '../catalog/core_configuration'
require_relative '../emitters/generic_fabric_emitter'
require_relative '../emitters/integration_artifact_emitter'
require_relative '../emitters/integration_emitter'
require_relative '../emitters/project_composition_emitter'

# Schedules structural emitters through the same resolved project contract.
module SocgenStructuralEmissionService
  module_function

  def call(resolved_ir, fabric_backend:, emit_typed_chain:)
    SocgenResolvedIR.validate!(resolved_ir)
    files = {}
    names = {}

    if fabric_backend
      merge_files!(files, SocgenCoreConfiguration.emit(resolved_ir))

      if emit_typed_chain
        typed = emit('typed_chain', resolved_ir, SocgenTypedChainEmitter,
                     'SOCGEN-E100', nil, method: :emit_resolved)
        names['typed_chain_smoke_name'] = typed.fetch(:smoke_name)
        names['typed_chain_wrapper_names'] = typed.fetch(:files).keys.reject do |name|
          name == names.fetch('typed_chain_smoke_name')
        end
        merge_files!(files, typed.fetch(:files))
      else
        names['typed_chain_wrapper_names'] = []
      end

      provider = bind(resolved_ir)
      merge_files!(files, provider.fetch(:files))
      names['project_provider_design_names'] = provider.fetch(:design_names)
      names['project_provider_simulation_names'] = provider.fetch(:simulation_names)
      names['project_provider_simulation_sources'] = provider.fetch(:simulation_sources, [])
      names['project_provider_artifact_names'] = provider.fetch(:artifact_names, [])
      resolved_ir = attach_fragment_contracts(resolved_ir, provider[:fragment_contracts])

      generic = emit('generic_fabric', resolved_ir, SocgenGenericFabricEmitter,
                     'SOCGEN-E530', 'generic fabric emission')
      names['fabric_template_name'] = generic.fetch(:template_name)
      names['fabric_template_smoke_name'] = generic.fetch(:smoke_name)
      [names.fetch('fabric_template_name'), names.fetch('fabric_template_smoke_name')].each do |name|
        files[name] = generic.fetch(name)
      end
    else
      names['typed_chain_wrapper_names'] = []
      names['project_provider_design_names'] = []
      names['project_provider_simulation_names'] = []
      names['project_provider_simulation_sources'] = []
      names['project_provider_artifact_names'] = []
    end

    contract = emit('contract', resolved_ir, SocgenContractEmitter,
                    'SOCGEN-E535', 'contract emission')
    merge_named_files!(files, contract)
    %i[package_name smoke_name wiring_name instance_contract_name control_contract_name].each do |key|
      names[key.to_s] = contract.fetch(key)
    end

    integration_artifact = emit(
      'integration_artifact', resolved_ir, SocgenIntegrationArtifactEmitter,
      'SOCGEN-E537', 'integration artifact emission'
    )
    merge_named_files!(files, integration_artifact)
    %i[profile_clock_constraint_name profile_contract_name profile_resolution_name
       profile_resolution_filelist_name profile_synthesis_filelist_name].each do |key|
      names[key.to_s] = integration_artifact.fetch(key)
    end
    names['profile_resolution_filelist'] = integration_artifact[
      names.fetch('profile_resolution_filelist_name')
    ]
    names['profile_synthesis_filelist'] = integration_artifact[
      names.fetch('profile_synthesis_filelist_name')
    ]

    integration = emit('integration', resolved_ir, SocgenIntegrationEmitter,
                       'SOCGEN-E540', 'integration emission')
    names['target_port_contract_name'] = integration.fetch(:contract_name)
    names['integration_shell_name'] = integration.fetch(:shell_name)
    names['target_port_connections'] = integration.fetch(:port_names).map do |name|
      "        .#{name}(#{name})"
    end
    [names.fetch('target_port_contract_name'), names.fetch('integration_shell_name')].each do |name|
      files[name] = integration.fetch(name)
    end

    composition = emit('composition', resolved_ir, SocgenCompositionEmitter,
                       'SOCGEN-E543', 'composition emission')
    unless composition.empty?
      merge_named_files!(files, composition)
      names['composition_file_names'] = composition.fetch(:file_names)
      names['design_top_name'] = composition.fetch(:design_top_name)
    end
    names['composition_file_names'] ||= []

    SocgenCompiler.deep_freeze(
      'resolved_ir' => resolved_ir,
      'files' => files,
      'names' => names
    )
  end

  def emit(name, ir, emitter, code, label, method: :emit)
    SocgenCompiler::EmitStage.call(name, ir) { |document| emitter.public_send(method, document) }.payload
  rescue emitter::Error => error
    message = label ? "#{label} failed: #{error.message}" : error.message
    raise SocgenDiagnostics::Error.new(message, code: code, context: 'structural emission service',
                                       hint: 'fix the ResolvedIR structural contract before emission')
  end

  def bind(ir)
    SocgenCompiler::BindStage.call(ir) { |document| SocgenProjectCompositionEmitter.emit(document) }.payload
  rescue SocgenProjectCompositionEmitter::Error => error
    raise SocgenDiagnostics::Error.new(
      "project provider emission failed: #{error.message}", code: 'SOCGEN-E530',
      context: 'structural emission service',
      hint: 'fix provider fragments and required connections before emission'
    )
  end

  def attach_fragment_contracts(ir, contracts)
    return ir unless contracts

    document = Marshal.load(Marshal.dump(ir))
    document.fetch('source_contract').fetch('project_resolution')['fragment_contracts'] = contracts
    SocgenResolvedIR.build(document)
  end

  def merge_named_files!(files, emission)
    emission.fetch(:file_names).each { |name| files[name] = emission.fetch(name) }
  end

  def merge_files!(files, additions)
    additions.each { |name, contents| files[name] = contents }
  end
end
