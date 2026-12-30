# frozen_string_literal: true

require 'pathname'

# Resolves backend-specific simulation and synthesis source closures. The
# planner returns immutable filelist contents; materialization belongs to the
# Resolved-IR filelist emitter.
module SocgenSourceClosurePlanner
  class Error < StandardError; end

  module_function

  def plan(context)
    root = File.expand_path(fetch(context, :root))
    out_dir = File.expand_path(fetch(context, :out_dir))
    backend = fetch(context, :backend).to_s
    ip_manifests = fetch(context, :ip_manifests)
    master_implementations = context.fetch(:master_implementations, [])
    provider_modes = context.fetch(:provider_modes, %w[simulation synthesis])
    emit_analysis_synthesis = context.fetch(:emit_analysis_synthesis, false) == true
    integration_sources = fetch(context, :integration_sources)
    names = fetch(context, :names)
    runtime_config_enabled = context.fetch(:runtime_config_enabled, false)
    wrapper_filelist = fetch(context, :wrapper_filelist)
    typed_chain_wrapper_names = fetch(context, :typed_chain_wrapper_names)
    project_provider_design_names = context.fetch(:project_provider_design_names, [])
    project_provider_simulation_names = context.fetch(:project_provider_simulation_names, [])
    project_provider_simulation_sources = context.fetch(:project_provider_simulation_sources, [])

    output_relative = lambda do |path|
      Pathname.new(File.join(root, path)).relative_path_from(Pathname.new(out_dir)).to_s
    end
    external_relative = lambda do |path|
      Pathname.new(path).relative_path_from(Pathname.new(out_dir)).to_s
    end
    generated = ->(name) { "generated/#{name}" }
    filelists = {}
    metadata = {
      'verilator_fabric_filelist_name' => nil,
      'vivado_resolved_filelist_name' => nil,
      'vivado_synthesis_resolved_filelist_name' => nil
    }
    provider_simulation_sources = master_implementations.flat_map do |implementation|
      implementation.fetch('sources').fetch('simulation', [])
    end.uniq
    provider_synthesis_sources = master_implementations.flat_map do |implementation|
      implementation.fetch('sources').fetch('synthesis', [])
    end.uniq
    provider_simulation_defines = master_implementations.flat_map do |implementation|
      implementation.fetch('defines').fetch('simulation', [])
    end.uniq
    provider_synthesis_defines = master_implementations.flat_map do |implementation|
      implementation.fetch('defines').fetch('synthesis', [])
    end.uniq
    analysis_synthesis_available = emit_analysis_synthesis && !master_implementations.empty? &&
      master_implementations.all? do |implementation|
        implementation.fetch('modes', provider_modes).include?('synthesis') &&
          !implementation.fetch('sources').fetch('synthesis', []).empty?
      end
    synthesis_requested = provider_modes.include?('synthesis')
    provider_design_sources = synthesis_requested ? provider_synthesis_sources : provider_simulation_sources
    provider_design_defines = synthesis_requested ? provider_synthesis_defines : provider_simulation_defines
    provider_include_dirs = manifest_include_dirs(ip_manifests, ['master_implementation_provider'])
                            .map { |path| "+incdir+#{output_relative.call(path)}" }
    generated_provider_include = master_implementations.any? do |implementation|
      implementation['configuration']
    end ? ['+incdir+generated'] : []
    provider_include_entries = provider_include_dirs + generated_provider_include
    unless master_implementations.empty?
      simulation_entries = provider_simulation_defines.map { |define| "+define+#{define}" } + provider_include_entries +
                           provider_simulation_sources.map { |path| output_relative.call(path) }
      filelists['master_provider_simulation.f'] = render(native_entries(simulation_entries))
      if provider_modes.include?('synthesis') || analysis_synthesis_available
        synthesis_entries = provider_synthesis_defines.map { |define| "+define+#{define}" } + provider_include_entries +
                            provider_synthesis_sources.map { |path| output_relative.call(path) }
        filelists['master_provider_synthesis.f'] = render(native_entries(synthesis_entries))
      end
    end

    smoke_sources = [generated.call(names.fetch(:package)), generated.call(names.fetch(:wiring)),
                     generated.call(names.fetch(:instance_contract)),
                     generated.call(names.fetch(:control_contract)),
                     generated.call(names.fetch(:integration_shell)), generated.call(names.fetch(:smoke))]
    filelists['verilator.f'] = render(smoke_sources)
    filelists['smoke.f'] = render(smoke_sources)

    profile_simulation_sources = ip_manifests.flat_map do |manifest|
      if manifest[:kind] == 'integration_profile'
        manifest.fetch(:integration_profile).fetch(:source_groups)
          .select { |group| group.fetch(:root) == 'workspace' }
          .select { |group| profile_compile_mode?(group.fetch(:compile, 'simulation'), 'simulation') }
          .flat_map { |group| group.fetch(:files) }
      else
        manifest[:sources]
      end
    end + provider_simulation_sources
    profile_simulation_incdirs = manifest_include_dirs(ip_manifests, %w[rtl vendor simulation master_implementation_provider])
                                 .map { |path| "+incdir+#{output_relative.call(path)}" }
    vivado_external_sources = (integration_sources + profile_simulation_sources).uniq
                              .map { |path| output_relative.call(path) }
    vivado_sources = (provider_simulation_defines.map { |define| "-d #{define}" } + generated_provider_include +
                      profile_simulation_incdirs + smoke_sources + wrapper_filelist + vivado_external_sources).uniq

    profile_resolution = context[:profile_resolution_filelist]
    if profile_resolution
      vivado_sources.concat(content_lines(profile_resolution))
      metadata['vivado_resolved_filelist_name'] = 'vivado_resolved.f'
      filelists['vivado_resolved.f'] = render(resolve_vivado_sources(
                                                vivado_sources, out_dir
                                              ))
    end

    profile_synthesis = context[:profile_synthesis_filelist]
    if profile_synthesis && provider_modes.include?('synthesis')
      synthesis_manifest_sources = ip_manifests
                                   .select { |manifest| %w[rtl vendor].include?(manifest[:kind]) }
                                   .flat_map { |manifest| manifest[:sources] }
                                   .map { |path| output_relative.call(path) }
      synthesis_sources = [*provider_synthesis_defines.map { |define| "-d #{define}" },
                           generated.call(names.fetch(:package)), generated.call(names.fetch(:wiring)),
                           generated.call(names.fetch(:instance_contract)),
                           generated.call(names.fetch(:control_contract)),
                           generated.call(names.fetch(:target_port_contract)), *wrapper_filelist,
                           *synthesis_manifest_sources,
                           *provider_synthesis_sources.map { |path| output_relative.call(path) },
                           *content_lines(profile_synthesis)].uniq
      metadata['vivado_synthesis_resolved_filelist_name'] = 'vivado_synthesis_resolved.f'
      filelists['vivado_synthesis_resolved.f'] = render(resolve_vivado_sources(
                                                          synthesis_sources, out_dir
                                                        ))
    end

    case backend
    when 'composition'
      design_manifest = manifest_sources(ip_manifests, %w[rtl vendor])
      simulation_manifest = manifest_sources(ip_manifests, ['simulation'])
      design_manifest_incdirs = manifest_include_dirs(ip_manifests, %w[rtl vendor])
                                .map { |path| "+incdir+#{output_relative.call(path)}" }
      simulation_manifest_incdirs = manifest_include_dirs(ip_manifests, ['simulation'])
                                    .map { |path| "+incdir+#{output_relative.call(path)}" }
      design_generated = [generated.call(names.fetch(:package)), generated.call(names.fetch(:fabric_template)),
                          *typed_chain_wrapper_names.map { |name| generated.call(name) },
                          generated.call(names.fetch(:design_top))]
      design = provider_design_defines.map { |define| "+define+#{define}" } + provider_include_entries + design_manifest_incdirs +
               design_manifest.map { |path| output_relative.call(path) } +
               provider_design_sources.map { |path| output_relative.call(path) } + design_generated
      simulation = provider_simulation_defines.map { |define| "+define+#{define}" } + provider_include_entries +
                   (design - provider_design_defines.map { |define| "+define+#{define}" } -
                    (provider_design_sources - provider_simulation_sources).map { |path| output_relative.call(path) }) +
                   provider_simulation_sources.map { |path| output_relative.call(path) } +
                   [generated.call(names.fetch(:fabric_template_smoke)),
                             generated.call(names.fetch(:typed_chain_smoke))] +
                   simulation_manifest_incdirs +
                   simulation_manifest.map { |path| output_relative.call(path) }
      add_backend_filelists(filelists, design, simulation)
    when 'generic_fabric', 'typed_fabric'
      design_manifest = manifest_sources(ip_manifests, %w[rtl vendor])
      simulation_manifest = manifest_sources(ip_manifests, ['simulation'])
      design_manifest_incdirs = manifest_include_dirs(ip_manifests, %w[rtl vendor])
                                .map { |path| "+incdir+#{output_relative.call(path)}" }
      simulation_manifest_incdirs = manifest_include_dirs(ip_manifests, ['simulation'])
                                    .map { |path| "+incdir+#{output_relative.call(path)}" }
      typed_generated = []
      verilator_options = []
      vivado_options = []
      design = provider_design_defines.map { |define| "+define+#{define}" } + provider_include_entries +
               design_manifest_incdirs +
               design_manifest.map { |path| output_relative.call(path) } +
               provider_design_sources.map { |path| output_relative.call(path) } +
               [generated.call(names.fetch(:package)), generated.call(names.fetch(:fabric_template))] +
               typed_chain_wrapper_names.map { |name| generated.call(name) } +
               project_provider_design_names.map { |name| generated.call(name) } + typed_generated
      simulation = provider_simulation_defines.map { |define| "+define+#{define}" } + provider_include_entries +
                   (design - provider_design_defines.map { |define| "+define+#{define}" } -
                    (provider_design_sources - provider_simulation_sources).map { |path| output_relative.call(path) }) +
                   provider_simulation_sources.map { |path| output_relative.call(path) } +
                   [generated.call(names.fetch(:fabric_template_smoke)),
                             generated.call(names.fetch(:typed_chain_smoke))] +
                   project_provider_simulation_sources.map { |path| output_relative.call(path) } +
                   project_provider_simulation_names.map { |name| generated.call(name) } +
                   simulation_manifest_incdirs +
                   simulation_manifest.map { |path| output_relative.call(path) }
      filelists['design.f'] = render((verilator_options + design).uniq)
      filelists['verilator.f'] = render((verilator_options + simulation).uniq)
      filelists['vivado.f'] = render(native_entries((vivado_options + simulation).uniq))
      if analysis_synthesis_available
        synthesis_design = provider_synthesis_defines.map { |define| "+define+#{define}" } +
                           provider_include_entries + design_manifest_incdirs +
                           design_manifest.map { |path| output_relative.call(path) } +
                           provider_synthesis_sources.map { |path| output_relative.call(path) } +
                           [generated.call(names.fetch(:package)), generated.call(names.fetch(:fabric_template))] +
                           typed_chain_wrapper_names.map { |name| generated.call(name) } +
                           project_provider_design_names.map { |name| generated.call(name) } + typed_generated
        filelists['synthesis.f'] = render((verilator_options + synthesis_design).uniq)
      end
    else
      filelists['vivado.f'] = render(native_entries(vivado_sources))
    end

    deep_freeze('filelists' => filelists, 'metadata' => metadata)
  rescue KeyError => error
    raise Error, "source-closure planning missing #{error.key}"
  rescue ArgumentError => error
    raise Error, "source-closure planning failed: #{error.message}"
  end

  def add_backend_filelists(filelists, design, simulation)
    filelists['design.f'] = render(design.uniq)
    filelists['verilator.f'] = render(simulation.uniq)
    filelists['vivado.f'] = render(native_entries(simulation.uniq))
  end

  def resolve_vivado_sources(entries, out_dir)
    options = []
    packages = []
    files = []
    seen = {}
    entries.each do |entry|
      next if entry.to_s.empty?

      normalized = if entry.start_with?('+incdir+')
                     "-i #{File.expand_path(entry.delete_prefix('+incdir+'), out_dir)}"
                   elsif entry.start_with?('+define+')
                     "-d #{entry.delete_prefix('+define+')}"
                   elsif entry.start_with?('-d ')
                     entry
                   elsif Pathname.new(entry).absolute?
                     File.expand_path(entry)
                   else
                     File.expand_path(entry, out_dir)
                   end
      next if seen[normalized]

      seen[normalized] = true
      if normalized.start_with?('-i ', '-d ')
        options << normalized
      elsif File.basename(normalized).end_with?('_pkg.sv')
        packages << normalized
      else
        files << normalized
      end
    end
    options + packages + files
  end

  def manifest_sources(manifests, kinds)
    manifests.select { |manifest| kinds.include?(manifest[:kind]) }.flat_map { |manifest| manifest[:sources] }
  end

  def manifest_include_dirs(manifests, kinds)
    manifests.select { |manifest| kinds.include?(manifest[:kind]) }
             .flat_map { |manifest| manifest.fetch(:include_dirs, []) }.uniq
  end

  def native_entries(entries)
    entries.map do |entry|
      if entry.start_with?('+incdir+')
        "-i #{entry.delete_prefix('+incdir+')}"
      elsif entry.start_with?('+define+')
        "-d #{entry.delete_prefix('+define+')}"
      else
        entry
      end
    end
  end

  def profile_compile_mode?(declared, requested)
    declared.to_s == 'both' || declared.to_s == requested
  end

  def content_lines(contents)
    contents.to_s.lines(chomp: true).reject(&:empty?)
  end

  def render(entries)
    entries.join("\n") + "\n"
  end

  def deep_freeze(value)
    case value
    when Hash
      value.each { |key, entry| deep_freeze(key); deep_freeze(entry) }
    when Array
      value.each { |entry| deep_freeze(entry) }
    end
    value.freeze
  end

  def fetch(context, key)
    context.fetch(key)
  end
end
