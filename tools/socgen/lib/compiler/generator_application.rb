#!/usr/bin/env ruby
# frozen_string_literal: true

# Deterministic SoC compiler orchestration. Core and IP implementations are
# selected from registered contracts; emission and publication use staged services.

require 'csv'
require 'digest'
require 'fileutils'
require 'optparse'
require 'open3'
require 'pathname'
require 'yaml'
require_relative '../planning/capability_planner'
require_relative 'artifact_emission_service'
require_relative '../catalog/catalog_loader'
require_relative '../contracts/cfg_abi'
require_relative '../contracts/sv_constant'
require_relative 'config_loader'
require_relative 'compiler'
require_relative '../catalog/core_catalog_loader'
require_relative '../diagnostics'
require_relative '../planning/fabric_budget'
require_relative '../project/address_allocator'
require_relative '../project/interrupt_allocator'
require_relative '../planning/management_planner'
require_relative '../project/project_resolver'
require_relative '../project/project_schema_validator'
require_relative '../catalog/provider_resolver'
require_relative '../catalog/core_configuration'
require_relative '../planning/performance_planner'
require_relative '../artifacts/publish'
require_relative '../project/resource_allocator'
require_relative 'schema_validator'
require_relative 'semantic_validator'
require_relative 'soc_ir'
require_relative '../planning/source_closure_planner'
require_relative '../artifacts/source_inventory'
require_relative 'structural_emission_service'
require_relative '../contracts/simulation_contract'
require_relative '../contracts/simulation_contract_validator'
require_relative '../catalog/software_provider_registry'
require_relative '../planning/topology_planner'
require_relative '../contracts/verification_settings'
require_relative '../emitters/filelist_emitter'

ROOT = File.expand_path('../../../..', __dir__)
CFG_ABI_PATH = File.join(ROOT, 'soc/ip/registers/ocn_cfg_registers.yaml')
# A workspace supplies its target adapters. Bind every adapter to the source
# digest even if the provider registry loads it indirectly.
PROJECT_EXTENSIONS = Dir.glob(
  ['tools/socgen/lib/providers/targets/**/*.rb', 'tools/platforms/fpga_emitter.rb',
   SocgenSoftwareProviderRegistry::MANIFEST], base: ROOT
).sort.freeze
GENERATOR_COMPONENTS = %w[
  tools/socgen/socgen.rb
  tools/socgen/lib/cli/project.rb
  tools/socgen/lib/project/project_template.rb
  tools/socgen/lib/compiler/generator_application.rb
  tools/socgen/lib/planning/capability_planner.rb
  tools/socgen/lib/compiler/artifact_emission_service.rb
  tools/socgen/lib/catalog/catalog_loader.rb
  tools/socgen/lib/catalog/catalog_implementation.rb
  tools/socgen/lib/contracts/connection_graph.rb
  tools/socgen/lib/project/address_allocator.rb
  tools/socgen/lib/project/interrupt_allocator.rb
  tools/socgen/runtime/build_riscv_firmware.sh
  tools/socgen/lib/contracts/firmware_elf_contract.rb
  tools/socgen/artifacts/verify_firmware_elf.rb
  tools/socgen/lib/contracts/cfg_abi.rb
  tools/socgen/lib/contracts/sv_constant.rb
  tools/socgen/lib/compiler/config_loader.rb
  tools/socgen/lib/compiler/compiler.rb
  tools/socgen/lib/catalog/core_catalog_loader.rb
  tools/socgen/lib/diagnostics.rb
  tools/socgen/lib/contracts/fragment_contract.rb
  tools/socgen/lib/artifacts/filelist_materializer.rb
  tools/socgen/lib/planning/fabric_budget.rb
  tools/socgen/lib/planning/management_planner.rb
  tools/socgen/lib/project/project_resolver.rb
  tools/socgen/lib/project/project_model.rb
  tools/socgen/lib/project/preset_overlay.rb
  tools/socgen/lib/project/project_resolution.rb
  tools/socgen/lib/project/project_schema_validator.rb
  tools/socgen/lib/project/platform_profile_loader.rb
  tools/socgen/lib/project/platform_profile_validator.rb
  tools/socgen/lib/artifacts/archive_verifier.rb
  tools/socgen/lib/artifacts/publish.rb
  tools/socgen/lib/catalog/software_provider_registry.rb
  tools/socgen/lib/catalog/source_bundle_loader.rb
  tools/socgen/lib/project/system_identity.rb
  tools/socgen/lib/compiler/structural_emission_service.rb
  tools/socgen/lib/catalog/capabilities.rb
  tools/socgen/lib/project/core_resolution.rb
  tools/socgen/lib/emitters/report_emitter.rb
  tools/socgen/lib/emitters/software_emitter.rb
  tools/socgen/lib/emitters/unified_manifest_emitter.rb
  tools/socgen/lib/emitters/project_composition_emitter.rb
  tools/socgen/lib/emitters/project_simulation_emitter.rb
  tools/socgen/lib/emitters/project_top_emitter.rb
  sim/tb/socgen/socgen_tb_master_scoreboard.sv
  sim/tb/socgen/socgen_tb_clock_reset.sv
  sim/tb/socgen/socgen_tb_memory.sv
  sim/tb/socgen/socgen_tb_axi_monitor.sv
  sim/tb/socgen/socgen_tb_finish_checker.sv
  tools/socgen/lib/emitters/endpoint_renderer.rb
  tools/socgen/lib/emitters/interrupt_router_emitter.rb
  tools/socgen/lib/emitters/sideband_link_emitter.rb
  tools/socgen/lib/providers/targets/base.rb
  tools/socgen/lib/providers/targets/fragment.rb
  tools/socgen/lib/providers/targets/registry.rb
  tools/socgen/lib/providers/masters/fragment.rb
  tools/socgen/lib/providers/masters/registry.rb
  tools/socgen/lib/providers/masters/default_registry.rb
  tools/socgen/lib/providers/masters/external_axi_master.rb
  tools/socgen/lib/providers/masters/axi_master.rb
  tools/socgen/lib/emitters/composition_emitter.rb
  tools/socgen/lib/emitters/contract_emitter.rb
  tools/socgen/lib/catalog/core_configuration.rb
  tools/socgen/lib/emitters/fpga_emitter.rb
  tools/socgen/lib/emitters/filelist_emitter.rb
  tools/socgen/lib/emitters/generic_fabric_emitter.rb
  tools/socgen/lib/emitters/integration_emitter.rb
  tools/socgen/lib/emitters/integration_artifact_emitter.rb
  tools/socgen/lib/catalog/provider_resolver.rb
  tools/socgen/lib/planning/performance_planner.rb
  tools/socgen/lib/project/resource_allocator.rb
  tools/socgen/lib/compiler/resolved_ir.rb
  tools/socgen/lib/compiler/schema_validator.rb
  tools/socgen/lib/compiler/semantic_validator.rb
  tools/socgen/lib/compiler/soc_ir.rb
  tools/socgen/lib/planning/source_closure_planner.rb
  tools/socgen/lib/artifacts/source_inventory.rb
  tools/socgen/lib/artifacts/software_dependencies.rb
  tools/socgen/lib/contracts/simulation_contract.rb
  tools/socgen/lib/contracts/simulation_contract_validator.rb
  tools/socgen/artifacts/validate_simulation_contract.rb
  tools/socgen/lib/planning/topology_planner.rb
  tools/socgen/lib/contracts/verification_settings.rb
  tools/socgen/lib/emitters/typed_chain_emitter.rb
].concat(PROJECT_EXTENSIONS).uniq.freeze
PROJECT_GENERATOR_COMPONENTS = GENERATOR_COMPONENTS.uniq.freeze

SocgenError = SocgenDiagnostics::Error

def fail_config(message, code: 'SOCGEN-E100', context: nil, hint: nil)
  raise SocgenError.new(message, code: code, context: context, hint: hint)
end

def integer(value, label)
  return value if value.is_a?(Integer)
  Integer(value.to_s, 0)
rescue ArgumentError, TypeError
  fail_config("#{label} must be an integer")
end

def map_value(value, label)
  fail_config("#{label} must be a map") unless value.is_a?(Hash)
  value
end

def array_value(value, label)
  fail_config("#{label} must be an array") unless value.is_a?(Array)
  value
end

def name_value(value, label)
  name = value.to_s
  fail_config("#{label} must be a non-empty identifier") unless name.match?(/\A[a-zA-Z][a-zA-Z0-9_]*\z/)
  name
end

def relative_path(path)
  path = path.to_s
  fail_config("source path must be relative: #{path}") if path.empty? || path.start_with?('/')
  fail_config("source path escapes repository: #{path}") if path.split('/').include?('..')
  path
end

def profile_path(path, label)
  value = path.to_s
  fail_config("#{label} must be a relative path") if value.empty? || value.start_with?('/')
  fail_config("#{label} must not contain parent traversal: #{value}") if value.split('/').include?('..')
  value
end

def environment_name(value, label)
  name = value.to_s
  fail_config("#{label} must be an environment variable name") unless name.match?(/\A[A-Z][A-Z0-9_]*\z/)
  name
end

def macro_value(value, label)
  macro = value.to_s
  fail_config("#{label} must be a macro name or NAME=value") unless macro.match?(/\A[A-Z][A-Z0-9_]*(?:=[^\s]+)?\z/)
  macro
end

def profile_realpath(root_path, relative, label, directory: false)
  root_real = File.realpath(root_path)
  candidate = File.expand_path(relative, root_real)
  fail_config("#{label} escapes resolved root") unless candidate == root_real || candidate.start_with?("#{root_real}#{File::SEPARATOR}")
  fail_config("#{label} does not exist: #{relative}") unless File.exist?(candidate)
  resolved = File.realpath(candidate)
  fail_config("#{label} resolves outside root: #{relative}") unless resolved == root_real || resolved.start_with?("#{root_real}#{File::SEPARATOR}")
  if directory
    fail_config("#{label} is not a directory: #{relative}") unless File.directory?(resolved)
  else
    fail_config("#{label} is not a file: #{relative}") unless File.file?(resolved)
  end
  resolved
end

def profile_compile_source?(path)
  path.to_s.match?(/\.(?:v|sv|vhd|vhdl)\z/i)
end

def profile_filelist_sources(root_path, filelist, filelist_root, label)
  root_real = File.realpath(root_path)
  list_real = profile_realpath(root_real, filelist, "#{label} filelist")
  base_real = profile_realpath(root_real, filelist_root, "#{label} filelist_root", directory: true)
  entries = File.readlines(list_real, chomp: true).filter_map do |raw_line|
    line = raw_line.strip
    next if line.empty? || line.start_with?('//', '#', ';', '+incdir+')
    line = line.delete_prefix('"').delete_suffix('"')
    relative_entry = File.basename(line.split(/\s+/, 2).first.to_s)
    fail_config("#{label} filelist contains invalid entry: #{raw_line}") if relative_entry.to_s.empty?
    candidate = Pathname.new(File.join(base_real, relative_entry)).relative_path_from(Pathname.new(root_real)).to_s
    candidate = candidate.tr('\\', '/')
    profile_path(candidate, "#{label} filelist entry")
    profile_realpath(root_real, candidate, "#{label} filelist entry")
    candidate
  end.uniq
  fail_config("#{label} filelist has no source entries") if entries.empty?
  [entries.select { |path| profile_compile_source?(path) }, entries.reject { |path| profile_compile_source?(path) }]
end

def repository_filelist_sources(repo_root, filelist, label)
  list_path = File.join(repo_root, filelist)
  fail_config("#{label} does not exist: #{filelist}") unless File.file?(list_path)
  File.readlines(list_path, chomp: true).filter_map.with_index do |raw_line, line_index|
    line = raw_line.strip
    next if line.empty? || line.start_with?('//', '#', ';', '+incdir+', '+define+')
    fail_config("#{label}:#{line_index + 1} contains options or whitespace") if line.match?(/\s/)
    source = relative_path(line)
    fail_config("#{label}:#{line_index + 1} is not an HDL source: #{source}") unless profile_compile_source?(source)
    fail_config("#{label}:#{line_index + 1} source does not exist: #{source}") unless
      File.file?(File.join(repo_root, source))
    source
  end
end

def profile_group_filelist(group, root_path, label)
  return [[], []] unless group[:filelist]

  profile_filelist_sources(root_path, group[:filelist], group[:filelist_root], label)
end

def resolve_integration_profiles(repo_root, profiles)
  profiles.map do |profile|
    profile_name = profile[:name]
    root_specs = [{ name: 'workspace', kind: 'workspace', path: '.', env: nil, required: true }, *profile[:source_roots]]
    roots = {}
    root_records = root_specs.map do |spec|
      if spec[:kind] == 'workspace'
        resolved_path = profile_realpath(repo_root, spec.fetch(:path, '.'),
                                         "integration profile #{profile_name} root #{spec[:name]}", directory: true)
        status = 'resolved'
      else
        env_name = spec[:env].to_s
        raw_path = ENV[env_name].to_s
        if raw_path.empty?
          if spec[:required]
            fail_config("integration profile #{profile_name} required root #{spec[:name]} is not set (#{env_name})")
          end
          roots[spec[:name]] = nil
          status = 'skipped_missing_env'
          resolved_path = nil
        else
          fail_config("integration profile #{profile_name} root #{spec[:name]} must be absolute: #{raw_path}") unless Pathname.new(raw_path).absolute?
          fail_config("integration profile #{profile_name} root #{spec[:name]} does not exist: #{raw_path}") unless File.directory?(raw_path)
          resolved_path = File.realpath(raw_path)
          status = 'resolved'
        end
      end
      roots[spec[:name]] = resolved_path
      { 'name' => spec[:name], 'kind' => spec[:kind], 'path' => spec[:path],
        'env' => spec[:env], 'required' => spec[:required],
        'resolved_path' => resolved_path, 'status' => status }
    end

    resolved_includes = []
    profile[:includes].each do |include_entry|
      root_path = roots[include_entry[:root]]
      if root_path.nil?
        if include_entry[:required]
          fail_config("integration profile #{profile_name} required include root #{include_entry[:root]} is unavailable")
        end
        resolved_includes << { 'root' => include_entry[:root], 'path' => include_entry[:path],
                               'required' => false, 'status' => 'skipped_missing_root' }
        next
      end
      resolved_path = profile_realpath(root_path, include_entry[:path], "integration profile #{profile_name} include", directory: true)
      resolved_includes << { 'root' => include_entry[:root], 'path' => include_entry[:path],
                             'required' => include_entry[:required], 'status' => 'resolved', 'resolved_path' => resolved_path }
    end

    resolved_groups = []
    profile[:source_groups].each do |group|
      root_path = roots[group[:root]]
      if root_path.nil?
        if group[:required]
          fail_config("integration profile #{profile_name} required source group #{group[:name]} root #{group[:root]} is unavailable")
        end
        resolved_groups << { 'name' => group[:name], 'root' => group[:root], 'compile' => group[:compile],
                             'required' => group[:required], 'status' => 'skipped_missing_root', 'files' => [] }
        next
      end
      filelist_sources, filelist_dependencies = profile_group_filelist(group, root_path,
                                                                        "integration profile #{profile_name} source #{group[:name]}")
      compile_files = (group[:files] + filelist_sources).uniq
      dependency_files = (group[:dependencies] + filelist_dependencies).uniq
      resolved_files = compile_files.map do |relative|
        resolved_path = profile_realpath(root_path, relative, "integration profile #{profile_name} source #{group[:name]}")
        { 'path' => relative, 'resolved_path' => resolved_path, 'bytes' => File.size(resolved_path),
          'sha256' => Digest::SHA256.file(resolved_path).hexdigest }
      end
      resolved_dependencies = dependency_files.map do |relative|
        resolved_path = profile_realpath(root_path, relative, "integration profile #{profile_name} dependency #{group[:name]}")
        { 'path' => relative, 'resolved_path' => resolved_path, 'bytes' => File.size(resolved_path),
          'sha256' => Digest::SHA256.file(resolved_path).hexdigest }
      end
      resolved_filelist = nil
      if group[:filelist]
        resolved_filelist = {
          'path' => group[:filelist], 'root' => group[:filelist_root],
          'resolved_path' => profile_realpath(root_path, group[:filelist], "integration profile #{profile_name} filelist #{group[:name]}"),
          'sha256' => Digest::SHA256.file(profile_realpath(root_path, group[:filelist], "integration profile #{profile_name} filelist #{group[:name]}")).hexdigest
        }
      end
      resolved_groups << { 'name' => group[:name], 'root' => group[:root], 'compile' => group[:compile],
                           'required' => group[:required], 'status' => 'resolved', 'files' => resolved_files,
                           'dependencies' => resolved_dependencies, 'filelist' => resolved_filelist }
    end

    {
      'name' => profile_name, 'version' => profile[:version], 'tool' => stringify_keys(profile[:tool]),
      'status' => 'resolved', 'roots' => root_records, 'includes' => resolved_includes,
      'defines' => profile[:defines], 'synthesis_defines' => profile[:synthesis_defines],
      'source_groups' => resolved_groups,
      'target_bindings' => stringify_keys(profile[:target_bindings]),
      'irq_bindings' => stringify_keys(profile[:irq_bindings]),
      'clock_reset_bindings' => stringify_keys(profile[:clock_reset_bindings]),
      'clock_constraints' => stringify_keys(profile[:clock_constraints]),
      'top_bindings' => stringify_keys(profile[:top_bindings])
    }
  end
end

def binding_capabilities(binding, label)
  return nil unless binding.key?('capabilities')

  value = map_value(binding['capabilities'], "#{label}.capabilities")
  id_widths = array_value(value['id_widths'], "#{label}.capabilities.id_widths").map do |width|
    parsed = integer(width, "#{label}.capabilities.id_widths")
    fail_config("#{label}.capabilities.id_widths must be non-negative") if parsed.negative?
    parsed
  end
  fail_config("#{label}.capabilities.id_widths is empty") if id_widths.empty?
  fail_config("#{label}.capabilities.id_widths has duplicates") unless id_widths.uniq.length == id_widths.length
  burst_types = array_value(value['burst_types'], "#{label}.capabilities.burst_types").map(&:to_s)
  legal_bursts = %w[single fixed incr wrap wrap4 incr4 wrap8 incr8 wrap16 incr16]
  fail_config("#{label}.capabilities.burst_types is empty or invalid") if
    burst_types.empty? || burst_types.any? { |burst| !legal_bursts.include?(burst) }
  max_burst_length = integer(value['max_burst_length'], "#{label}.capabilities.max_burst_length")
  max_outstanding = integer(value['max_outstanding'], "#{label}.capabilities.max_outstanding")
  fail_config("#{label}.capabilities.max_burst_length must be 1..256") unless max_burst_length.between?(1, 256)
  fail_config("#{label}.capabilities.max_outstanding must be positive") unless max_outstanding.positive?
  ordering = value['ordering'].to_s
  fail_config("#{label}.capabilities.ordering is invalid") unless %w[in_order per_id].include?(ordering)
  posted_write = value['posted_write']
  fail_config("#{label}.capabilities.posted_write must be boolean") unless [true, false].include?(posted_write)
  response = value['response'].to_s
  fail_config("#{label}.capabilities.response is invalid") unless
    %w[axi_resp ahb_two_cycle_error pslverr].include?(response)
  reset_owner = name_value(value['reset_owner'], "#{label}.capabilities.reset_owner")
  isolation = value['isolation']
  fail_config("#{label}.capabilities.isolation must be boolean") unless [true, false].include?(isolation)
  modes = array_value(value['modes'], "#{label}.capabilities.modes").map(&:to_s)
  fail_config("#{label}.capabilities.modes is empty or invalid") if
    modes.empty? || modes.any? { |mode| !%w[synthesis simulation].include?(mode) }
  fail_config("#{label}.capabilities.modes has duplicates") unless modes.uniq.length == modes.length
  { id_widths: id_widths, burst_types: burst_types, max_burst_length: max_burst_length,
    max_outstanding: max_outstanding, ordering: ordering, posted_write: posted_write,
    response: response, reset_owner: reset_owner, isolation: isolation, modes: modes }
end

def load_ip_manifests(repo_root, paths)
  manifests = array_value(paths, 'ip_manifests')
  names = []
  manifests.map.with_index do |manifest_path, index|
    path = relative_path(manifest_path)
    absolute = File.join(repo_root, path)
    fail_config("IP manifest does not exist: #{path}") unless File.file?(absolute)
    manifest = YAML.safe_load(File.read(absolute), permitted_classes: [], aliases: false)
    map_value(manifest, "ip_manifest[#{index}]")
    schema = integer(manifest['schema'], "IP manifest #{path}.schema")
    fail_config("IP manifest #{path} has unsupported schema") unless schema == 1
    name = name_value(manifest['name'], "IP manifest #{path}.name")
    fail_config("duplicate IP manifest #{name}") if names.include?(name)
    names << name
    kind = manifest['kind'].to_s
    fail_config("IP manifest #{name} has invalid kind") unless
      %w[rtl simulation vendor integration_profile master_implementation_provider].include?(kind)

    if kind == 'integration_profile'
      profile_version = integer(manifest['profile_version'], "IP manifest #{name}.profile_version")
      fail_config("IP manifest #{name} has unsupported profile_version") unless profile_version == 1
      tool = map_value(manifest['tool'], "IP manifest #{name}.tool")
      %w[vendor simulator language].each do |field|
        fail_config("IP manifest #{name}.tool.#{field} is missing") if tool[field].to_s.empty?
      end
      source_roots = array_value(manifest.fetch('source_roots', []), "IP manifest #{name}.source_roots").map.with_index do |entry, root_index|
        map_value(entry, "IP manifest #{name}.source_roots[#{root_index}]")
        root_name = name_value(entry['name'], "IP manifest #{name}.source_roots[#{root_index}].name")
        root_kind = entry.fetch('kind', 'external').to_s
        fail_config("IP manifest #{name} source root #{root_name} has invalid kind") unless %w[external workspace].include?(root_kind)
        env = entry['env']
        root_path = entry['path']
        fail_config("IP manifest #{name} external source root #{root_name} must declare env") if root_kind == 'external' && env.to_s.empty?
        fail_config("IP manifest #{name} external source root #{root_name} cannot define path") if root_kind == 'external' && root_path
        environment_name(env, "IP manifest #{name} source root #{root_name}.env") if env
        fail_config("IP manifest #{name} source root #{root_name} cannot define env for workspace root") if root_kind == 'workspace' && env
        root_path = profile_path(root_path || '.', "IP manifest #{name} source root #{root_name}.path") if root_kind == 'workspace'
        if root_kind == 'workspace'
          profile_realpath(repo_root, root_path, "IP manifest #{name} source root #{root_name}", directory: true)
        end
        { name: root_name, kind: root_kind, path: root_path, env: env&.to_s,
          required: entry.fetch('required', true) == true }
      end
      root_names = %w[workspace] + source_roots.map { |entry| entry[:name] }
      fail_config("IP manifest #{name} has duplicate source roots") unless root_names.uniq.length == root_names.length
      external_envs = source_roots.filter_map { |entry| entry[:env] }
      fail_config("IP manifest #{name} has duplicate source root environments") unless external_envs.uniq.length == external_envs.length

      source_groups = array_value(manifest.fetch('source_groups', []), "IP manifest #{name}.source_groups").map.with_index do |group, group_index|
        map_value(group, "IP manifest #{name}.source_groups[#{group_index}]")
        group_name = name_value(group['name'], "IP manifest #{name}.source_groups[#{group_index}].name")
        group_root = name_value(group['root'], "IP manifest #{name}.source_groups[#{group_index}].root")
        fail_config("IP manifest #{name} source group #{group_name} refers to unknown root #{group_root}") unless root_names.include?(group_root)
        filelist = group['filelist'] ? profile_path(group['filelist'], "IP manifest #{name} source group #{group_name}.filelist") : nil
        filelist_root = if filelist
                          profile_path(group.fetch('filelist_root', File.dirname(filelist)),
                                       "IP manifest #{name} source group #{group_name}.filelist_root")
                        end
        files = array_value(group.fetch('files', []), "IP manifest #{name}.source_groups[#{group_index}].files").map.with_index do |source, source_index|
          label = "IP manifest #{name}.source_groups[#{group_index}].files[#{source_index}]"
          path_value = profile_path(source, label)
          if group_root == 'workspace'
            fail_config("IP manifest #{name} source group #{group_name} source does not exist: #{path_value}") unless File.file?(File.join(repo_root, path_value))
          end
          path_value
        end
        filelist_files = []
        filelist_dependencies = []
        if filelist && group_root == 'workspace'
          filelist_files, filelist_dependencies = profile_filelist_sources(repo_root, filelist, filelist_root,
                                                                             "IP manifest #{name} source group #{group_name}")
        end
        files = (files + filelist_files).uniq
        explicit_dependencies = array_value(group.fetch('dependencies', []),
                                             "IP manifest #{name}.source_groups[#{group_index}].dependencies").map.with_index do |dependency, dependency_index|
          label = "IP manifest #{name}.source_groups[#{group_index}].dependencies[#{dependency_index}]"
          path_value = profile_path(dependency, label)
          if group_root == 'workspace'
            fail_config("IP manifest #{name} source group #{group_name} dependency does not exist: #{path_value}") unless
              File.file?(File.join(repo_root, path_value))
          end
          path_value
        end
        filelist_dependencies.each do |dependency|
          fail_config("IP manifest #{name} source group #{group_name} dependency does not exist: #{dependency}") unless
            File.file?(File.join(repo_root, dependency))
        end
        compile_files = files.select { |source| profile_compile_source?(source) }
        non_compile_files = files.reject { |source| profile_compile_source?(source) }
        compile_mode = group.fetch('compile', 'simulation').to_s
        fail_config("IP manifest #{name} source group #{group_name}.compile must be simulation, synthesis, or both") unless
          %w[simulation synthesis both].include?(compile_mode)
        { name: group_name, root: group_root, files: compile_files,
          dependencies: (explicit_dependencies + non_compile_files + filelist_dependencies).uniq,
          filelist: filelist, filelist_root: filelist_root, compile: compile_mode,
          required: group.fetch('required', true) == true }
      end
      group_names = source_groups.map { |group| group[:name] }
      fail_config("IP manifest #{name} has duplicate source groups") unless group_names.uniq.length == group_names.length

      includes = array_value(manifest.fetch('includes', []), "IP manifest #{name}.includes").map.with_index do |entry, include_index|
        map_value(entry, "IP manifest #{name}.includes[#{include_index}]")
        include_root = name_value(entry['root'], "IP manifest #{name}.includes[#{include_index}].root")
        fail_config("IP manifest #{name} include refers to unknown root #{include_root}") unless root_names.include?(include_root)
        path_value = profile_path(entry['path'], "IP manifest #{name}.includes[#{include_index}].path")
        if include_root == 'workspace'
          fail_config("IP manifest #{name} include does not exist: #{path_value}") unless File.directory?(File.join(repo_root, path_value))
        end
        root_spec = include_root == 'workspace' ? { required: true } : source_roots.find { |root| root[:name] == include_root }
        { root: include_root, path: path_value, required: entry.fetch('required', root_spec.fetch(:required)) == true }
      end

      defines = array_value(manifest.fetch('defines', []), "IP manifest #{name}.defines").map.with_index do |macro, macro_index|
        macro_value(macro, "IP manifest #{name}.defines[#{macro_index}]")
      end
      synthesis_defines = array_value(manifest.fetch('synthesis_defines', []), "IP manifest #{name}.synthesis_defines").map.with_index do |macro, macro_index|
        macro_value(macro, "IP manifest #{name}.synthesis_defines[#{macro_index}]")
      end
      target_bindings = array_value(manifest.fetch('target_bindings', []), "IP manifest #{name}.target_bindings").map.with_index do |binding, binding_index|
        map_value(binding, "IP manifest #{name}.target_bindings[#{binding_index}]")
        target = name_value(binding['target'], "IP manifest #{name}.target_bindings[#{binding_index}].target")
        protocol = binding['protocol'].to_s
        width = integer(binding['data_width'], "IP manifest #{name} target binding #{target}.data_width")
        clock_domain = name_value(binding['clock_domain'], "IP manifest #{name} target binding #{target}.clock_domain")
        reset_signal = name_value(binding['reset_signal'], "IP manifest #{name} target binding #{target}.reset_signal")
        fabric_port = name_value(binding.fetch('fabric_port', target), "IP manifest #{name} target binding #{target}.fabric_port")
        fabric_index = binding.key?('fabric_index') ? integer(binding['fabric_index'], "IP manifest #{name} target binding #{target}.fabric_index") : nil
        fail_config("IP manifest #{name} target binding #{target}.fabric_index must be non-negative") if fabric_index && fabric_index.negative?
        instance_module = name_value(binding['instance_module'], "IP manifest #{name} target binding #{target}.instance_module")
        source_group = name_value(binding['source_group'], "IP manifest #{name} target binding #{target}.source_group")
        fail_config("IP manifest #{name} target binding #{target} has unsupported protocol") unless %w[axi4 apb3 apb4 ahb_lite].include?(protocol)
        fail_config("IP manifest #{name} target binding #{target} has invalid data width") unless [32, 64].include?(width)
        fail_config("IP manifest #{name} target binding #{target} refers to unknown source group #{source_group}") unless group_names.include?(source_group)
        capabilities = binding_capabilities(binding, "IP manifest #{name} target binding #{target}")
        { target: target, protocol: protocol, data_width: width, clock_domain: clock_domain,
          reset_signal: reset_signal, fabric_port: fabric_port, fabric_index: fabric_index,
          instance_module: instance_module, source_group: source_group, capabilities: capabilities }
      end
      binding_names = target_bindings.map { |binding| binding[:target] }
      fail_config("IP manifest #{name} has duplicate integration target bindings") unless binding_names.uniq.length == binding_names.length
      target_bindings.group_by { |binding| binding[:fabric_port] }.each do |fabric_port, entries|
        indices = entries.map { |binding| binding[:fabric_index] }
        if entries.length > 1 && indices.any?(&:nil?)
          fail_config("IP manifest #{name} fabric_port #{fabric_port} has multiple targets but missing fabric_index")
        end
        indexed = indices.compact
        fail_config("IP manifest #{name} fabric_port #{fabric_port} has duplicate fabric_index") unless indexed.uniq.length == indexed.length
      end
      source_group_by_name = source_groups.to_h { |group| [group[:name], group] }
      target_bindings.each do |binding|
        group = source_group_by_name.fetch(binding[:source_group])
        if group[:root] == 'workspace'
          module_pattern = /\bmodule\s+(?:automatic\s+)?#{Regexp.escape(binding[:instance_module])}\b/
          defined = group[:files].any? { |source| File.read(File.join(repo_root, source)).match?(module_pattern) }
          fail_config("IP manifest #{name} target binding #{binding[:target]} instance_module #{binding[:instance_module]} is absent from workspace source group #{group[:name]}") unless defined
        end
      end

      irq_bindings = array_value(manifest.fetch('irq_bindings', []), "IP manifest #{name}.irq_bindings").map.with_index do |binding, binding_index|
        map_value(binding, "IP manifest #{name}.irq_bindings[#{binding_index}]")
        irq_name = name_value(binding['name'], "IP manifest #{name}.irq_bindings[#{binding_index}].name")
        source = integer(binding['source'], "IP manifest #{name}.irq_bindings[#{binding_index}].source")
        fail_config("IP manifest #{name} IRQ #{irq_name} source must be positive") unless source.positive?
        owner = name_value(binding['owner'], "IP manifest #{name} IRQ #{irq_name}.owner")
        clock_domain = name_value(binding['clock_domain'], "IP manifest #{name} IRQ #{irq_name}.clock_domain")
        sync_chain = array_value(binding.fetch('sync_chain', []), "IP manifest #{name} IRQ #{irq_name}.sync_chain").map do |stage|
          name_value(stage, "IP manifest #{name} IRQ #{irq_name}.sync_chain stage")
        end
        fail_config("IP manifest #{name} IRQ #{irq_name} sync_chain is empty") if sync_chain.empty?
        { name: irq_name, source: source, owner: owner, clock_domain: clock_domain, sync_chain: sync_chain,
          plic_target: binding.fetch('plic_target', 'machine_external').to_s }
      end
      irq_sources = irq_bindings.map { |binding| binding[:source] }
      fail_config("IP manifest #{name} has duplicate integration IRQ sources") unless irq_sources.uniq.length == irq_sources.length

      clock_reset_bindings = array_value(manifest.fetch('clock_reset_bindings', []), "IP manifest #{name}.clock_reset_bindings").map.with_index do |binding, binding_index|
        map_value(binding, "IP manifest #{name}.clock_reset_bindings[#{binding_index}]")
        domain = name_value(binding['domain'], "IP manifest #{name}.clock_reset_bindings[#{binding_index}].domain")
        clock = name_value(binding['clock'], "IP manifest #{name} clock #{domain}.clock")
        reset = name_value(binding['reset'], "IP manifest #{name} clock #{domain}.reset")
        source = name_value(binding['source'], "IP manifest #{name} clock #{domain}.source")
        reset_owner = name_value(binding.fetch('reset_owner', source), "IP manifest #{name} clock #{domain}.reset_owner")
        { domain: domain, clock: clock, reset: reset, source: source, reset_owner: reset_owner }
      end
      clock_names = clock_reset_bindings.map { |binding| binding[:domain] }
      fail_config("IP manifest #{name} has duplicate clock/reset domains") unless clock_names.uniq.length == clock_names.length

      clock_constraints = array_value(manifest.fetch('clock_constraints', []), "IP manifest #{name}.clock_constraints").map.with_index do |binding, binding_index|
        map_value(binding, "IP manifest #{name}.clock_constraints[#{binding_index}]")
        domain = name_value(binding['domain'], "IP manifest #{name}.clock_constraints[#{binding_index}].domain")
        fail_config("IP manifest #{name} clock constraint #{domain} is not declared") unless clock_names.include?(domain)
        begin
          period_ns = Float(binding.fetch('period_ns'))
        rescue ArgumentError, TypeError, KeyError
          fail_config("IP manifest #{name} clock constraint #{domain}.period_ns must be a positive number")
        end
        fail_config("IP manifest #{name} clock constraint #{domain}.period_ns must be finite and positive") unless period_ns.finite? && period_ns.positive?
        virtual = binding.fetch('virtual', false)
        fail_config("IP manifest #{name} clock constraint #{domain}.virtual must be boolean") unless [true, false].include?(virtual)
        port = binding['port']
        if virtual
          fail_config("IP manifest #{name} virtual clock constraint #{domain} must not specify port") unless port.nil?
        else
          port = name_value(port, "IP manifest #{name} clock constraint #{domain}.port")
        end
        { domain: domain, period_ns: period_ns, virtual: virtual, port: port }
      end
      constraint_domains = clock_constraints.map { |binding| binding[:domain] }
      fail_config("IP manifest #{name} has duplicate clock constraints") unless constraint_domains.uniq.length == constraint_domains.length
      fail_config("IP manifest #{name} clock constraints do not cover all clock/reset domains") unless constraint_domains.sort == clock_names.sort
      physical_ports = clock_constraints.reject { |binding| binding[:virtual] }.map { |binding| binding[:port] }
      fail_config("IP manifest #{name} clock constraints reuse a top-level port") unless physical_ports.uniq.length == physical_ports.length

      top_bindings = array_value(manifest.fetch('top_bindings', []), "IP manifest #{name}.top_bindings").map.with_index do |top, top_index|
        map_value(top, "IP manifest #{name}.top_bindings[#{top_index}]")
        top_name = name_value(top['name'], "IP manifest #{name}.top_bindings[#{top_index}].name")
        module_name = name_value(top['module'], "IP manifest #{name} top #{top_name}.module")
        testbench = name_value(top['testbench'], "IP manifest #{name} top #{top_name}.testbench")
        marker = top['pass_marker'].to_s
        fail_config("IP manifest #{name} top #{top_name}.pass_marker is missing") unless marker.match?(/\A[A-Z][A-Z0-9_]*\z/)
        { name: top_name, module: module_name, testbench: testbench, pass_marker: marker }
      end
      top_names = top_bindings.map { |top| top[:name] }
      fail_config("IP manifest #{name} has duplicate top bindings") unless top_names.uniq.length == top_names.length

      local_profile_sources = source_groups.select { |group| group[:root] == 'workspace' }.flat_map { |group| group[:files] }.uniq
      local_profile_dependencies = source_groups.select { |group| group[:root] == 'workspace' }.flat_map { |group| group[:dependencies] }.uniq
      profile = {
        name: name, manifest_path: path, version: profile_version, tool: tool, source_roots: source_roots, source_groups: source_groups,
        includes: includes, defines: defines, synthesis_defines: synthesis_defines,
        target_bindings: target_bindings, irq_bindings: irq_bindings,
        clock_reset_bindings: clock_reset_bindings, clock_constraints: clock_constraints,
        top_bindings: top_bindings, dependencies: local_profile_dependencies
      }
      next({ path: path, schema: schema, name: name, kind: kind, interfaces: [], clocks: clock_names,
             resets: clock_reset_bindings.map { |binding| binding[:reset] }, sources: local_profile_sources,
             include_dirs: [], profile_dependencies: local_profile_dependencies,
             target_bindings: [], provider_classes: [], integration_profile: profile })
    end
    interfaces = array_value(manifest.fetch('interfaces', []), "IP manifest #{name}.interfaces")
    interfaces.each_with_index do |interface, interface_index|
      map_value(interface, "IP manifest #{name}.interfaces[#{interface_index}]")
      name_value(interface['name'], "IP manifest #{name}.interface.name")
      fail_config("IP manifest #{name} interface protocol is missing") if interface['protocol'].to_s.empty?
      fail_config("IP manifest #{name} interface direction is missing") if interface['direction'].to_s.empty?
    end
    clocks = array_value(manifest.fetch('clocks', []), "IP manifest #{name}.clocks").map(&:to_s)
    resets = array_value(manifest.fetch('resets', []), "IP manifest #{name}.resets").map(&:to_s)
    include_dirs = array_value(manifest.fetch('include_dirs', []),
                               "IP manifest #{name}.include_dirs").map.with_index do |directory, directory_index|
      include_dir = relative_path(directory)
      fail_config("IP manifest #{name} include_dirs[#{directory_index}] does not exist: #{include_dir}") unless
        File.directory?(File.join(repo_root, include_dir))
      include_dir
    end
    fail_config("IP manifest #{name} include_dirs has duplicates") unless include_dirs.uniq.length == include_dirs.length
    source_paths = array_value(manifest.fetch('sources', []), "IP manifest #{name}.sources").map { |source| relative_path(source) }
    filelist_dependencies = array_value(manifest.fetch('headers', []), "IP manifest #{name}.headers")
                            .map { |header| relative_path(header) }
    source_filelists = array_value(manifest.fetch('source_filelists', []),
                                   "IP manifest #{name}.source_filelists").map.with_index do |entry, filelist_index|
      map_value(entry, "IP manifest #{name}.source_filelists[#{filelist_index}]")
      filelist = relative_path(entry['filelist'])
      filelist_root = relative_path(entry.fetch('filelist_root', File.dirname(filelist)))
      compile_sources, dependencies = profile_filelist_sources(
        repo_root, filelist, filelist_root, "IP manifest #{name}.source_filelists[#{filelist_index}]"
      )
      filelist_dependencies.concat([filelist, *dependencies])
      compile_sources
    end
    source_paths = (source_paths + source_filelists.flatten).uniq
    source_paths.each do |source|
      fail_config("IP manifest #{name} source does not exist: #{source}") unless File.file?(File.join(repo_root, source))
    end
    if kind == 'master_implementation_provider'
      implementation = map_value(manifest['master_implementation'], "IP manifest #{name}.master_implementation")
      compatible_masters = array_value(implementation['compatible_masters'],
                                       "IP manifest #{name}.master_implementation.compatible_masters").map do |master|
        name_value(master, "IP manifest #{name}.master_implementation.compatible_masters entry")
      end
      fail_config("IP manifest #{name} compatible_masters is empty") if compatible_masters.empty?
      fail_config("IP manifest #{name} compatible_masters has duplicates") unless
        compatible_masters.uniq.length == compatible_masters.length
      top_module = name_value(implementation['top_module'], "IP manifest #{name}.master_implementation.top_module")
      wrapper_module = name_value(implementation['wrapper_module'],
                                  "IP manifest #{name}.master_implementation.wrapper_module")
      protocol = implementation['protocol'].to_s
      fail_config("IP manifest #{name} master protocol is unsupported") unless %w[axi4 ahb_lite].include?(protocol)
      data_width = integer(implementation['data_width'], "IP manifest #{name}.master_implementation.data_width")
      address_width = integer(implementation['address_width'], "IP manifest #{name}.master_implementation.address_width")
      id_width = integer(implementation['id_width'], "IP manifest #{name}.master_implementation.id_width")
      fail_config("IP manifest #{name} master data width is invalid") unless [32, 64].include?(data_width)
      fail_config("IP manifest #{name} master address width must be 32") unless address_width == 32
      fail_config("IP manifest #{name} master ID width is invalid") if id_width.negative?
      clock_domain = name_value(implementation['clock_domain'],
                                "IP manifest #{name}.master_implementation.clock_domain")
      reset_polarity = implementation['reset_polarity'].to_s
      fail_config("IP manifest #{name} reset polarity is invalid") unless
        %w[active_low active_high].include?(reset_polarity)
      implementation_modes = array_value(implementation['modes'],
                                         "IP manifest #{name}.master_implementation.modes").map(&:to_s)
      fail_config("IP manifest #{name} implementation modes are empty or invalid") if
        implementation_modes.empty? || implementation_modes.any? { |mode| !%w[simulation synthesis].include?(mode) }
      fail_config("IP manifest #{name} implementation modes have duplicates") unless
        implementation_modes.uniq.length == implementation_modes.length
      capabilities = array_value(implementation.fetch('capabilities', []),
                                 "IP manifest #{name}.master_implementation.capabilities").map do |capability|
        name_value(capability, "IP manifest #{name}.master_implementation.capability")
      end
      fail_config("IP manifest #{name} implementation capabilities have duplicates") unless
        capabilities.uniq.length == capabilities.length

      define_map = map_value(implementation.fetch('defines', {}),
                             "IP manifest #{name}.master_implementation.defines")
      defines_by_mode = %w[simulation synthesis].to_h do |mode|
        values = array_value(define_map.fetch(mode, []),
                             "IP manifest #{name}.master_implementation.defines.#{mode}").map.with_index do |macro, macro_index|
          macro_value(macro, "IP manifest #{name}.master_implementation.defines.#{mode}[#{macro_index}]")
        end
        fail_config("IP manifest #{name} #{mode} defines have duplicates") unless values.uniq.length == values.length
        [mode, values]
      end

      dependencies_from_filelist = []
      source_groups = array_value(implementation['source_groups'],
                                  "IP manifest #{name}.master_implementation.source_groups").map.with_index do |group, group_index|
        map_value(group, "IP manifest #{name}.master_implementation.source_groups[#{group_index}]")
        group_name = name_value(group['name'],
                                "IP manifest #{name}.master_implementation.source_groups[#{group_index}].name")
        compile = group.fetch('compile', 'simulation').to_s
        fail_config("IP manifest #{name} source group #{group_name} compile mode is invalid") unless
          %w[simulation synthesis both].include?(compile)
        files = array_value(group.fetch('files', []),
                            "IP manifest #{name}.master_implementation.source_groups[#{group_index}].files").map do |source|
          source_path = relative_path(source)
          fail_config("IP manifest #{name} source group #{group_name} source does not exist: #{source_path}") unless
            File.file?(File.join(repo_root, source_path))
          source_path
        end
        if group.key?('filelist')
          filelist = relative_path(group['filelist'])
          files.concat(repository_filelist_sources(
                         repo_root, filelist,
                         "IP manifest #{name} source group #{group_name} filelist"
                       ))
          dependencies_from_filelist << filelist
        end
        files.uniq!
        fail_config("IP manifest #{name} source group #{group_name} is empty") if files.empty?
        fail_config("IP manifest #{name} source group #{group_name} has duplicate files") unless files.uniq.length == files.length
        { name: group_name, compile: compile, files: files }
      end
      group_names = source_groups.map { |group| group[:name] }
      fail_config("IP manifest #{name} has duplicate master source groups") unless group_names.uniq.length == group_names.length
      dependencies = array_value(implementation.fetch('dependencies', []),
                                 "IP manifest #{name}.master_implementation.dependencies").map do |dependency|
        dependency_path = relative_path(dependency)
        fail_config("IP manifest #{name} dependency does not exist: #{dependency_path}") unless
          File.file?(File.join(repo_root, dependency_path))
        dependency_path
      end
      dependencies.concat(dependencies_from_filelist).uniq!
      required_tokens = array_value(implementation.fetch('required_tokens', []),
                                    "IP manifest #{name}.master_implementation.required_tokens").map(&:to_s)
      forbidden_tokens = array_value(implementation.fetch('forbidden_tokens', []),
                                     "IP manifest #{name}.master_implementation.forbidden_tokens").map(&:to_s)
      fail_config("IP manifest #{name} token audits contain an empty token") if
        (required_tokens + forbidden_tokens).any?(&:empty?)
      fail_config("IP manifest #{name} token audits overlap") unless (required_tokens & forbidden_tokens).empty?
      integration = implementation['integration']
      if integration
        map_value(integration, "IP manifest #{name}.master_implementation.integration")
        integration_kind = integration['kind'].to_s
        fail_config("IP manifest #{name} master integration kind is invalid") unless
          integration_kind == 'flat_axi_master'
        integration['adapter_module'] = name_value(
          integration['adapter_module'],
          "IP manifest #{name}.master_implementation.integration.adapter_module"
        )
        %w[ports axi_ports].each do |field|
          value = map_value(integration[field],
                            "IP manifest #{name}.master_implementation.integration.#{field}")
          value.each do |role, signal|
            value[role] = name_value(signal,
                                     "IP manifest #{name}.master_implementation.integration.#{field}.#{role}")
          end
        end
        if integration.key?('constants')
          constants = map_value(integration['constants'],
                                "IP manifest #{name}.master_implementation.integration.constants")
          integration['constants'] = constants.to_h do |port, value|
            port_name = name_value(port,
                                   "IP manifest #{name}.master_implementation.integration.constants port")
            begin
              [port_name, SocgenSvConstant.normalize(value)]
            rescue ArgumentError => error
              fail_config("IP manifest #{name} integration constant #{port_name} #{error.message}")
            end
          end
        end
      end
      all_implementation_sources = source_groups.flat_map { |group| group[:files] }.uniq
      module_text = all_implementation_sources.to_h do |source|
        [source, File.read(File.join(repo_root, source))]
      end
      { top_module => 'top_module', wrapper_module => 'wrapper_module' }.each do |module_name, field|
        pattern = /\bmodule\s+(?:automatic\s+)?#{Regexp.escape(module_name)}\b/
        count = module_text.values.sum { |text| text.scan(pattern).length }
        fail_config("IP manifest #{name} #{field} #{module_name} must be defined exactly once, found #{count}") unless count == 1
      end
      configuration = SocgenCoreConfiguration.validate(implementation['configuration'], root: repo_root)
      dependencies << configuration.fetch('emitter') if configuration
      master_implementation = {
        manifest_path: path, root: repo_root, compatible_masters: compatible_masters,
        top_module: top_module, wrapper_module: wrapper_module, protocol: protocol,
        data_width: data_width, address_width: address_width, id_width: id_width,
        clock_domain: clock_domain, reset_polarity: reset_polarity, modes: implementation_modes,
        capabilities: capabilities, defines: defines_by_mode, source_groups: source_groups,
        dependencies: dependencies, required_tokens: required_tokens, forbidden_tokens: forbidden_tokens,
        integration: integration, configuration: configuration
      }
      next({ path: path, schema: schema, name: name, kind: kind, interfaces: interfaces,
             clocks: clocks, resets: resets, sources: [], include_dirs: include_dirs, profile_dependencies: [],
             target_bindings: [], provider_classes: [], master_implementation: master_implementation })
    end
    target_bindings = array_value(manifest.fetch('target_bindings', []), "IP manifest #{name}.target_bindings").map.with_index do |binding, binding_index|
      map_value(binding, "IP manifest #{name}.target_bindings[#{binding_index}]")
      target = name_value(binding['target'], "IP manifest #{name}.target_bindings[#{binding_index}].target")
      protocol = binding['protocol'].to_s
      width = integer(binding['data_width'], "IP manifest #{name}.target_bindings[#{binding_index}].data_width")
      domain = binding['clock_domain'].to_s
      instance_module = name_value(binding['instance_module'], "IP manifest #{name} target binding #{target}.instance_module")
      integration_owner = name_value(binding['integration_owner'], "IP manifest #{name} target binding #{target}.integration_owner")
      fail_config("IP manifest #{name} target binding #{target} has unsupported protocol") unless %w[axi4 apb3 apb4 ahb_lite].include?(protocol)
      fail_config("IP manifest #{name} target binding #{target} has invalid data width") unless [32, 64].include?(width)
      fail_config("IP manifest #{name} target binding #{target} is missing clock_domain") if domain.empty?
      module_pattern = /\bmodule\s+(?:automatic\s+)?#{Regexp.escape(instance_module)}\b/
      unless source_paths.any? { |source| File.read(File.join(repo_root, source)).match?(module_pattern) }
        fail_config("IP manifest #{name} target binding #{target} instance_module #{instance_module} is absent from declared sources")
      end
      owner_pattern = /\bmodule\s+(?:automatic\s+)?#{Regexp.escape(integration_owner)}\b/
      unless source_paths.any? { |source| File.read(File.join(repo_root, source)).match?(owner_pattern) }
        fail_config("IP manifest #{name} target binding #{target} integration_owner #{integration_owner} is absent from declared sources")
      end
      fabric_port = name_value(binding.fetch('fabric_port', target), "IP manifest #{name} target binding #{target}.fabric_port")
      fabric_index = binding.key?('fabric_index') ? integer(binding['fabric_index'], "IP manifest #{name} target binding #{target}.fabric_index") : nil
      fail_config("IP manifest #{name} target binding #{target}.fabric_index must be non-negative") if fabric_index && fabric_index.negative?
      capabilities = binding_capabilities(binding, "IP manifest #{name} target binding #{target}")
      { target: target, protocol: protocol, data_width: width, clock_domain: domain,
        fabric_port: fabric_port, fabric_index: fabric_index,
        instance_module: instance_module, integration_owner: integration_owner, capabilities: capabilities }
    end
    binding_names = target_bindings.map { |binding| binding[:target] }
    fail_config("IP manifest #{name} has duplicate target bindings") unless binding_names.uniq.length == binding_names.length
    target_bindings.group_by { |binding| binding[:fabric_port] }.each do |fabric_port, entries|
      indices = entries.map { |binding| binding[:fabric_index] }
      if entries.length > 1 && indices.any?(&:nil?)
        fail_config("IP manifest #{name} fabric_port #{fabric_port} has multiple targets but missing fabric_index")
      end
      indexed = indices.compact
      fail_config("IP manifest #{name} fabric_port #{fabric_port} has duplicate fabric_index") unless indexed.uniq.length == indexed.length
    end
    provider_classes = array_value(manifest.fetch('provider_classes', []), "IP manifest #{name}.provider_classes").map.with_index do |provider, provider_index|
      map_value(provider, "IP manifest #{name}.provider_classes[#{provider_index}]")
      class_name = name_value(provider['name'], "IP manifest #{name}.provider_classes[#{provider_index}].name")
      protocols = array_value(provider['protocols'], "IP manifest #{name} provider class #{class_name}.protocols").map(&:to_s)
      fail_config("IP manifest #{name} provider class #{class_name} protocols are empty or invalid") if
        protocols.empty? || protocols.any? { |protocol| !%w[axi4 apb3 apb4 ahb_lite].include?(protocol) }
      data_widths = array_value(provider['data_widths'], "IP manifest #{name} provider class #{class_name}.data_widths").map do |width|
        integer(width, "IP manifest #{name} provider class #{class_name}.data_widths")
      end
      fail_config("IP manifest #{name} provider class #{class_name} data widths are empty or invalid") if
        data_widths.empty? || data_widths.any? { |width| ![32, 64].include?(width) }
      instance_module = name_value(provider['instance_module'], "IP manifest #{name} provider class #{class_name}.instance_module")
      integration_owner = name_value(provider.fetch('integration_owner', instance_module),
                                     "IP manifest #{name} provider class #{class_name}.integration_owner")
      capabilities = binding_capabilities(provider, "IP manifest #{name} provider class #{class_name}")
      fail_config("IP manifest #{name} provider class #{class_name} lacks capability contract") unless capabilities
      [instance_module, integration_owner].each do |module_name|
        module_pattern = /\bmodule\s+(?:automatic\s+)?#{Regexp.escape(module_name)}\b/
        unless source_paths.any? { |source| File.read(File.join(repo_root, source)).match?(module_pattern) }
          fail_config("IP manifest #{name} provider class #{class_name} module #{module_name} is absent from declared sources")
        end
      end
      { name: class_name, protocols: protocols, data_widths: data_widths,
        instance_module: instance_module, integration_owner: integration_owner, capabilities: capabilities }
    end
    provider_class_names = provider_classes.map { |provider| provider[:name] }
    fail_config("IP manifest #{name} has duplicate provider classes") unless
      provider_class_names.uniq.length == provider_class_names.length
    { path: path, schema: schema, name: name, kind: kind, interfaces: interfaces, clocks: clocks, resets: resets,
      sources: source_paths, include_dirs: include_dirs, profile_dependencies: filelist_dependencies.uniq,
      target_bindings: target_bindings, provider_classes: provider_classes }
  end
end

def sha256(path)
  Digest::SHA256.file(path).hexdigest
end

def generator_components(profile)
  case profile
  when 'project' then PROJECT_GENERATOR_COMPONENTS
  when 'fabric_component' then GENERATOR_COMPONENTS.uniq
  else fail_config("unsupported generator profile #{profile}", code: 'SOCGEN-E701')
  end
end

def generator_digest(components)
  content = components.sort.map do |path|
    absolute = File.join(ROOT, path)
    fail_config("generator component does not exist: #{path}", code: 'SOCGEN-E701') unless File.file?(absolute)
    "#{path}\0#{sha256(absolute)}\n"
  end.join
  Digest::SHA256.hexdigest(content)
end

def yaml_dump(value)
  YAML.dump(value).sub(/\A---\s*\n/, '')
end

# normalized.yaml is an inter-tool contract.  Internal parser records use
# symbol keys for readability, but serialized output must be safely consumable
# by YAML.safe_load without enabling arbitrary Ruby classes.
def stringify_keys(value)
  case value
  when Hash
    value.each_with_object({}) { |(key, entry), result| result[key.to_s] = stringify_keys(entry) }
  when Array
    value.map { |entry| stringify_keys(entry) }
  else
    value
  end
end

begin
compiler_input = SocgenCompiler.prepare(ARGV, root: ROOT, cwd: Dir.pwd)
options = compiler_input.is_a?(SocgenCompiler::Request) ? compiler_input.to_h : compiler_input.request.to_h

if options[:verify]
  verification_result = SocgenCompiler::VerifyStage.call(
    compiler_input, root: ROOT,
    component_resolver: method(:generator_components),
    generator_digest: method(:generator_digest), sha256: method(:sha256)
  )
  puts "SOCGEN_VERIFY_PASS config=#{verification_result.config} " \
       "outputs=#{verification_result.outputs} sources=#{verification_result.sources}"
  exit 0
end

config_path = compiler_input.config_path
input_kind = compiler_input.input_kind
allocation_lock_path = compiler_input.request.allocation_lock
config = compiler_input.config
config_source_paths = compiler_input.config_sources
source_overrides = {}
source_aliases = {}
if input_kind == 'project_spec'
  project_source = Pathname.new(config_path).relative_path_from(Pathname.new(ROOT)).to_s.tr('\\', '/')
  source_aliases[project_source] = 'project.yaml'
  source_overrides['project.yaml'] = config_path
  if allocation_lock_path
    allocation_lock_source = Pathname.new(allocation_lock_path)
                                     .relative_path_from(Pathname.new(ROOT)).to_s.tr('\\', '/')
    source_aliases[allocation_lock_source] = 'allocation_lock.yaml'
    source_overrides['allocation_lock.yaml'] = allocation_lock_path
  end
end
config_source_paths = config_source_paths.map { |path| source_aliases.fetch(path, path) }.uniq.sort.freeze
active_generator_profile = compiler_input.generator_profile
active_generator_components = generator_components(active_generator_profile)
schema = compiler_input.schema
config_name = compiler_input.config_name
backend = compiler_input.backend
adapter_catalog_path = nil
adapter_catalog = nil
if config.key?('adapter_catalog')
  adapter_catalog_path = relative_path(config['adapter_catalog'])
  begin
    adapter_catalog = SocgenCapabilityPlanner.load(File.join(ROOT, adapter_catalog_path))
  rescue SocgenCapabilityPlanner::Error => error
    fail_config(error.message)
  end
end
verification_settings = SocgenVerificationSettings.resolve(config)
features = verification_settings.features
verification = verification_settings.verification
platform = verification_settings.platform
runtime_iterations = verification_settings.runtime_iterations
runtime_profile = verification_settings.runtime_profile
cdc_features = verification_settings.cdc_features
qos_features = verification_settings.qos_features
runtime_config_features = verification_settings.runtime_config_features
clock_ratios = verification_settings.clock_ratios
random_phase = verification_settings.random_phase
reset_matrix = verification_settings.reset_matrix
fifo_states = verification_settings.fifo_states
qos_enabled = verification_settings.qos_enabled
qos_policy = verification_settings.qos_policy
qos_levels = verification_settings.qos_levels
qos_aging_cycles = verification_settings.qos_aging_cycles
qos_runtime_config = verification_settings.qos_runtime_config
manifest_paths = array_value(config.fetch('ip_manifests'), 'ip_manifests')
if %w[typed_fabric generic_fabric composition].include?(backend)
  # Compile the shared packages before any platform sources that import them.
  builtin = 'soc/ip/cdc_por.yaml'
  manifest_paths = [builtin] + (manifest_paths - [builtin])
end
ip_manifests = load_ip_manifests(ROOT, manifest_paths)

fabric = map_value(config['fabric'], 'fabric')
fabric_width = integer(fabric['data_width'], 'fabric.data_width')
address_width = integer(fabric['address_width'], 'fabric.address_width')
local_id_width = integer(fabric['local_id_width'], 'fabric.local_id_width')
target_id_width = integer(fabric['target_id_width'], 'fabric.target_id_width')
fabric_clock_domain = fabric.fetch('clock_domain', 'fabric').to_s
fail_config('fabric.data_width must be 32 or 64') unless [32, 64].include?(fabric_width)
fail_config('fabric.address_width must be 32') unless address_width == 32
fail_config('fabric.local_id_width must be positive') unless local_id_width.positive?
fail_config('fabric.target_id_width must be >= local_id_width') if target_id_width < local_id_width

masters = SocgenResourceAllocator.array(array_value(config['masters'], 'masters'), label: 'masters')
fail_config('at least one master is required') if masters.empty?
master_names = masters.map { |entry| name_value(entry['name'], 'master.name') }
fail_config('master names must be unique') unless master_names.uniq.length == master_names.length
masters.each_with_index do |master, index|
  map_value(master, "master[#{index}]")
  protocol = master['protocol'].to_s
  width = integer(master['data_width'], "master #{master_names[index]}.data_width")
  id_width = integer(master['id_width'], "master #{master_names[index]}.id_width")
  fail_config("master #{master_names[index]} has unsupported protocol #{protocol}") unless %w[axi4 ahb_lite].include?(protocol)
  fail_config("master #{master_names[index]} has invalid data width") unless [32, 64].include?(width)
  fail_config("master #{master_names[index]} has invalid id width") if id_width.negative?
  fail_config("master #{master_names[index]} is missing clock_domain") if master['clock_domain'].to_s.empty?
end

targets = SocgenResourceAllocator.map(map_value(config['targets'], 'targets'), label: 'targets')
fail_config('at least one target is required') if targets.empty?
target_names = targets.keys.map { |name| name_value(name, 'target.name') }
targets.each do |name, target|
  map_value(target, "target #{name}")
  protocol = target['protocol'].to_s
  width = integer(target['data_width'], "target #{name}.data_width")
  id_width = integer(target['id_width'] || 0, "target #{name}.id_width")
  fail_config("target #{name} has unsupported protocol #{protocol}") unless %w[axi4 apb3 apb4 ahb_lite].include?(protocol)
  fail_config("target #{name} has invalid data width") unless [32, 64].include?(width)
  fail_config("target #{name} has invalid id width") if id_width.negative?
  fail_config("target #{name} is missing clock_domain") if target['clock_domain'].to_s.empty?
  if %w[apb3 apb4 ahb_lite].include?(protocol) && width != 32
    fail_config("target #{name}: #{protocol} must be 32-bit")
  end
end

# A full generated fabric must not rely on an implicit hand-maintained target
# list.  Each target needs one manifest-declared provider with the same bus
# contract.  Smaller topology-only configurations retain the intentionally
# lighter metadata used by early schema tests.
provider_by_target = {}
if adapter_catalog
  ip_manifests.each do |manifest|
    manifest[:target_bindings].each do |binding|
      target_name = binding[:target]
      fail_config("IP manifest #{manifest[:name]} binds undefined target #{target_name}") unless targets.key?(target_name)
      fail_config("target #{target_name} has multiple IP manifest providers") if provider_by_target.key?(target_name)
      provider_by_target[target_name] = [manifest[:name], binding]
    end
  end
  target_names.each do |target_name|
    provider = provider_by_target[target_name]
    if provider && adapter_catalog && !provider[1][:capabilities] && targets.fetch(target_name).key?('provider_class')
      requested_class = name_value(targets.fetch(target_name)['provider_class'], "target #{target_name}.provider_class")
      matches = ip_manifests.filter_map do |manifest|
        provider_class = manifest.fetch(:provider_classes, []).find { |entry| entry[:name] == requested_class }
        [manifest[:name], provider_class] if provider_class
      end
      fail_config("target #{target_name} provider class #{requested_class} is undefined") if matches.empty?
      fail_config("target #{target_name} provider class #{requested_class} is ambiguous") if matches.length > 1
      class_manifest, provider_class = matches.first
      target = targets.fetch(target_name)
      fail_config("target #{target_name} protocol is unsupported by provider class #{requested_class}") unless
        provider_class[:protocols].include?(target['protocol'].to_s)
      fail_config("target #{target_name} width is unsupported by provider class #{requested_class}") unless
        provider_class[:data_widths].include?(integer(target['data_width'], "target #{target_name}.data_width"))
      provider[1][:capabilities] = provider_class[:capabilities]
      provider[1][:provider_class] = requested_class
      provider[0] = "#{provider[0]}+#{class_manifest}:#{requested_class}"
    end
    if !provider && targets.fetch(target_name).key?('provider_class')
      requested_class = name_value(targets.fetch(target_name)['provider_class'], "target #{target_name}.provider_class")
      matches = ip_manifests.filter_map do |manifest|
        provider_class = manifest.fetch(:provider_classes, []).find { |entry| entry[:name] == requested_class }
        [manifest[:name], provider_class] if provider_class
      end
      fail_config("target #{target_name} provider class #{requested_class} is undefined") if matches.empty?
      fail_config("target #{target_name} provider class #{requested_class} is ambiguous") if matches.length > 1
      provider_name, provider_class = matches.first
      target = targets.fetch(target_name)
      fail_config("target #{target_name} protocol is unsupported by provider class #{requested_class}") unless
        provider_class[:protocols].include?(target['protocol'].to_s)
      fail_config("target #{target_name} width is unsupported by provider class #{requested_class}") unless
        provider_class[:data_widths].include?(integer(target['data_width'], "target #{target_name}.data_width"))
      binding = {
        target: target_name, protocol: target['protocol'].to_s,
        data_width: integer(target['data_width'], "target #{target_name}.data_width"),
        clock_domain: target['clock_domain'].to_s, fabric_port: target_name, fabric_index: nil,
        instance_module: provider_class[:instance_module], integration_owner: provider_class[:integration_owner],
        capabilities: provider_class[:capabilities], provider_class: requested_class
      }
      provider = ["#{provider_name}:#{requested_class}", binding]
      provider_by_target[target_name] = provider
    end
    fail_config("#{backend} target #{target_name} has no IP manifest provider") unless provider
    provider_name, binding = provider
    target = targets.fetch(target_name)
    fail_config("target #{target_name} protocol mismatches IP manifest #{provider_name}") unless binding[:protocol] == target['protocol'].to_s
    fail_config("target #{target_name} width mismatches IP manifest #{provider_name}") unless binding[:data_width] == integer(target['data_width'], "target #{target_name}.data_width")
    fail_config("target #{target_name} clock domain mismatches IP manifest #{provider_name}") unless binding[:clock_domain] == target['clock_domain'].to_s
    fail_config("target #{target_name} provider #{provider_name} lacks capability contract") if adapter_catalog && !binding[:capabilities]
  end
end

clock_domains = map_value(config['clock_domains'], 'clock_domains')
clock_domains.each do |name, domain|
  map_value(domain, "clock_domain #{name}")
  fail_config("clock_domain #{name} is missing clock") if domain['clock'].to_s.empty?
  fail_config("clock_domain #{name} is missing reset") if domain['reset'].to_s.empty?
end
known_domains = clock_domains.keys.map(&:to_s)
fabric_emission_enabled = %w[composition generic_fabric typed_fabric].include?(backend)
if fabric_emission_enabled
  fail_config("fabric refers to unknown clock_domain #{fabric_clock_domain}") unless known_domains.include?(fabric_clock_domain)
end
(masters + targets.values).each do |entry|
  domain = entry['clock_domain'].to_s
  fail_config("unknown clock_domain #{domain}") unless known_domains.include?(domain)
end
provider_modes = SocgenProviderResolver.modes(config)
master_implementations = SocgenProviderResolver.resolve_master_implementations(
  masters: masters, manifests: ip_manifests, modes: provider_modes, address_width: address_width
)
if adapter_catalog
  target_names.each do |target_name|
    provider_name, binding = provider_by_target.fetch(target_name)
    target = targets.fetch(target_name)
    capabilities = binding.fetch(:capabilities)
    endpoint = {
      name: target_name, direction: 'target', protocol: target['protocol'].to_s,
      data_width: integer(target['data_width'], "target #{target_name}.data_width"),
      id_width: integer(target['id_width'] || 0, "target #{target_name}.id_width"),
      clock_domain: target['clock_domain'].to_s,
      reset_owner: clock_domains.fetch(target['clock_domain'].to_s).fetch('source', 'soc').to_s,
      isolation: target.fetch('isolation', false) == true,
      transaction: map_value(target.fetch('transaction', {}), "target #{target_name}.transaction")
    }
    requested = SocgenCapabilityPlanner.endpoint_capabilities(endpoint)
    fail_config("target #{target_name} ID width is unsupported by provider #{provider_name}") unless
      capabilities[:id_widths].include?(endpoint[:id_width])
    missing_bursts = requested[:burst_types] - capabilities[:burst_types]
    fail_config("target #{target_name} burst types are unsupported by provider #{provider_name}: #{missing_bursts.join(',')}") unless missing_bursts.empty?
    fail_config("target #{target_name} burst length exceeds provider #{provider_name}") if
      requested[:max_burst_length] > capabilities[:max_burst_length]
    fail_config("target #{target_name} outstanding exceeds provider #{provider_name}") if
      requested[:max_outstanding] > capabilities[:max_outstanding]
    fail_config("target #{target_name} ordering mismatches provider #{provider_name}") unless
      requested[:ordering] == capabilities[:ordering]
    fail_config("target #{target_name} posted write is unsupported by provider #{provider_name}") if
      requested[:posted_write] && !capabilities[:posted_write]
    fail_config("target #{target_name} response semantics mismatch provider #{provider_name}") unless
      requested[:response] == capabilities[:response]
    fail_config("target #{target_name} reset owner mismatches provider #{provider_name}") unless
      requested[:reset_owner] == capabilities[:reset_owner]
    fail_config("target #{target_name} isolation is unsupported by provider #{provider_name}") if
      requested[:isolation] && !capabilities[:isolation]
    missing_modes = provider_modes - capabilities[:modes]
    fail_config("target #{target_name} provider #{provider_name} lacks modes: #{missing_modes.join(',')}") unless missing_modes.empty?
  end
end

regions = SocgenResourceAllocator.array(array_value(config['regions'], 'regions'), label: 'regions')
fail_config('at least one region is required') if regions.empty?
region_names = regions.map { |entry| name_value(entry['name'], 'region.name') }
fail_config('region names must be unique') unless region_names.uniq.length == region_names.length
target_set = target_names.to_h { |name| [name, true] }
master_set = master_names.to_h { |name| [name, true] }
region_data = regions.map.with_index do |region, index|
  map_value(region, "region[#{index}]")
  name = region_names[index]
  target = name_value(region['target'], "region #{name}.target")
  fail_config("region #{name} target #{target} is undefined") unless target_set[target]
  start_addr = integer(region['start'], "region #{name}.start")
  end_addr = integer(region['end'], "region #{name}.end")
  fail_config("region #{name} has invalid range") unless start_addr >= 0 && start_addr < end_addr && end_addr <= (1 << address_width)
  access = array_value(region['access'], "region #{name}.access").map(&:to_s)
  fail_config("region #{name}.access is empty") if access.empty?
  access.each { |master| fail_config("region #{name} refers to unknown master #{master}") unless master_set[master] }
  entry = { name: name, target: target, start: start_addr, end: end_addr, access: access }
  entry[:attributes] = map_value(region['attributes'], "region #{name}.attributes") if region.key?('attributes')
  if region.key?('implementation')
    implementation = map_value(region['implementation'], "region #{name}.implementation")
    entry[:implementation] = {
      implemented_size: integer(implementation['implemented_size'], "region #{name}.implemented_size"),
      out_of_capacity: implementation.fetch('out_of_capacity', '').to_s
    }
  end
  entry
end
region_data.sort_by { |entry| entry[:start] }.each_cons(2) do |left, right|
  fail_config("regions #{left[:name]} and #{right[:name]} overlap") if left[:end] > right[:start]
end

reference_map_path = nil
if config.key?('reference_map')
  reference_map_path = relative_path(config['reference_map'])
  reference_map_file = File.join(ROOT, reference_map_path)
  fail_config("reference map does not exist: #{reference_map_path}") unless File.file?(reference_map_file)
  reference_map = YAML.safe_load(File.read(reference_map_file), permitted_classes: [], aliases: false)
  map_value(reference_map, 'reference_map')
  fail_config('reference_map has unsupported version') unless integer(reference_map['version'], 'reference_map.version') == 1
  reference_windows = array_value(reference_map['windows'], 'reference_map.windows')
  reference_by_name = reference_windows.to_h do |window|
    map_value(window, 'reference_map.window')
    name = name_value(window['name'], 'reference_map.window.name')
    [name, window]
  end
  fail_config('reference_map has duplicate window names') unless reference_by_name.length == reference_windows.length
  fail_config('reference_map region set does not match configuration') unless reference_by_name.keys.sort == region_names.sort
  region_data.each do |region|
    window = reference_by_name.fetch(region[:name])
    fail_config("reference_map target mismatch for #{region[:name]}") unless window['target'].to_s == region[:target]
    fail_config("reference_map range mismatch for #{region[:name]}") unless integer(window['start'], "reference_map #{region[:name]}.start") == region[:start] && integer(window['end'], "reference_map #{region[:name]}.end") == region[:end]
    map_access = array_value(window['access'], "reference_map #{region[:name]}.access").map(&:to_s).sort
    fail_config("reference_map access mismatch for #{region[:name]}") unless map_access == region[:access].sort
  end
end

master_by_name = masters.each_with_index.to_h { |master, index| [master_names[index], master] }
region_by_name = region_data.to_h { |region| [region[:name], region] }
expected_paths = region_data.flat_map { |region| region[:access].map { |master| [master, region[:name]] } }.sort
path_planning = config.fetch('path_planning', 'explicit').to_s
fail_config("unsupported path_planning #{path_planning}") unless %w[explicit capability].include?(path_planning)
if path_planning == 'capability'
  fail_config('path_planning capability requires adapter_catalog') unless adapter_catalog
  fail_config('path_planning capability forbids explicit bridges') if config.key?('bridges')
  fail_config('path_planning capability forbids explicit paths') if config.key?('paths')
  bridge_data = []
  planner_fabric_for_paths = {
    data_width: fabric_width, local_id_width: local_id_width, target_id_width: target_id_width,
    clock_domain: fabric_clock_domain
  }
  master_chains = masters.each_with_index.to_h do |master, index|
    endpoint = {
      name: master_names[index], direction: 'ingress', protocol: master['protocol'].to_s,
      data_width: integer(master['data_width'], "master #{master_names[index]}.data_width"),
      id_width: integer(master['id_width'], "master #{master_names[index]}.id_width"),
      clock_domain: master['clock_domain'].to_s, force_cdc: master.fetch('cdc', false) == true
    }
    begin
      [master_names[index], SocgenCapabilityPlanner.plan_ingress(adapter_catalog, endpoint, planner_fabric_for_paths)[:chain]]
    rescue SocgenCapabilityPlanner::Error => error
      fail_config(error.message)
    end
  end
  target_chains = target_names.to_h do |name|
    target = targets.fetch(name)
    endpoint = {
      name: name, direction: 'target', protocol: target['protocol'].to_s,
      data_width: integer(target['data_width'], "target #{name}.data_width"),
      id_width: integer(target['id_width'] || 0, "target #{name}.id_width"),
      clock_domain: target['clock_domain'].to_s, force_cdc: target.fetch('cdc', false) == true
    }
    begin
      [name, SocgenCapabilityPlanner.plan_target(adapter_catalog, endpoint, planner_fabric_for_paths)[:chain]]
    rescue SocgenCapabilityPlanner::Error => error
      fail_config(error.message)
    end
  end
  path_data = expected_paths.map do |master_name, region_name|
    region = region_by_name.fetch(region_name)
    chain = [*master_chains.fetch(master_name).reject { |entry| entry == 'direct' },
             'normalized_axi_fabric',
             *target_chains.fetch(region[:target]).reject { |entry| entry == 'direct' }]
    cdc_seen = chain.any? { |entry| entry.include?('cdc') }
    master_domain = master_by_name.fetch(master_name)['clock_domain'].to_s
    target = targets.fetch(region[:target])
    cdc_required = master_domain != fabric_clock_domain || target['clock_domain'].to_s != fabric_clock_domain ||
                   master_by_name.fetch(master_name).fetch('cdc', false) == true || target.fetch('cdc', false) == true
    fail_config("auto path #{master_name}->#{region_name} lacks required CDC") if cdc_required && !cdc_seen
    { master: master_name, region: region_name, target: region[:target], bridges: chain,
      cdc: cdc_seen, cdc_required: cdc_required }
  end
else
  bridges = map_value(config.fetch('bridges'), 'bridges')
  fail_config('at least one bridge is required') if bridges.empty?
  bridge_data = bridges.map do |name, bridge|
    bridge_name = name_value(name, 'bridge.name')
    map_value(bridge, "bridge #{bridge_name}")
    from_protocol = bridge['from_protocol'].to_s
    to_protocol = bridge['to_protocol'].to_s
    from_width = integer(bridge['from_width'], "bridge #{bridge_name}.from_width")
    to_width = integer(bridge['to_width'], "bridge #{bridge_name}.to_width")
    fail_config("bridge #{bridge_name} has unsupported input protocol") unless %w[axi4 ahb_lite].include?(from_protocol)
    fail_config("bridge #{bridge_name} has unsupported output protocol") unless %w[axi4 apb3 apb4 ahb_lite].include?(to_protocol)
    fail_config("bridge #{bridge_name} has invalid width") unless [32, 64].include?(from_width) && [32, 64].include?(to_width)
    if %w[apb3 apb4 ahb_lite].include?(to_protocol) && to_width != 32
      fail_config("bridge #{bridge_name}: #{to_protocol} output must be 32-bit")
    end
    { name: bridge_name, from_protocol: from_protocol, to_protocol: to_protocol,
      from_width: from_width, to_width: to_width, cdc: bridge.fetch('cdc', false) == true }
  end
  bridge_by_name = bridge_data.to_h { |bridge| [bridge[:name], bridge] }
  paths = array_value(config.fetch('paths'), 'paths')
  seen_paths = {}
  path_data = paths.map.with_index do |path, index|
    map_value(path, "path[#{index}]")
    master_name = name_value(path['master'], "path[#{index}].master")
    region_name = name_value(path['region'], "path[#{index}].region")
    fail_config("path refers to unknown master #{master_name}") unless master_by_name.key?(master_name)
    fail_config("path refers to unknown region #{region_name}") unless region_by_name.key?(region_name)
    key = [master_name, region_name]
    fail_config("duplicate path #{master_name}->#{region_name}") if seen_paths[key]
    seen_paths[key] = true
    region = region_by_name.fetch(region_name)
    fail_config("path #{master_name}->#{region_name} is not permitted by region access") unless region[:access].include?(master_name)
    chain = array_value(path['bridges'], "path #{master_name}->#{region_name}.bridges").map { |bridge| name_value(bridge, 'path.bridge') }
    fail_config("path #{master_name}->#{region_name} has no bridge") if chain.empty?
    protocol = master_by_name.fetch(master_name)['protocol'].to_s
    width = integer(master_by_name.fetch(master_name)['data_width'], "master #{master_name}.data_width")
    cdc_seen = false
    chain.each do |bridge_name|
      bridge = bridge_by_name[bridge_name]
      fail_config("path #{master_name}->#{region_name} refers to unknown bridge #{bridge_name}") unless bridge
      fail_config("path #{master_name}->#{region_name} protocol mismatch at #{bridge_name}") unless bridge[:from_protocol] == protocol
      fail_config("path #{master_name}->#{region_name} width mismatch at #{bridge_name}") unless bridge[:from_width] == width
      protocol = bridge[:to_protocol]
      width = bridge[:to_width]
      cdc_seen ||= bridge[:cdc]
    end
    target = targets.fetch(region[:target])
    fail_config("path #{master_name}->#{region_name} does not reach target protocol") unless protocol == target['protocol'].to_s
    fail_config("path #{master_name}->#{region_name} does not reach target width") unless width == integer(target['data_width'], "target #{region[:target]}.data_width")
    master_domain = master_by_name.fetch(master_name)['clock_domain'].to_s
    target_domain = target['clock_domain'].to_s
    cdc_required = master_domain != target_domain || target.fetch('cdc', false) == true
    fail_config("path #{master_name}->#{region_name} lacks required CDC") if cdc_required && !cdc_seen
    { master: master_name, region: region_name, target: region[:target], bridges: chain,
      cdc: cdc_seen, cdc_required: cdc_required }
  end
  fail_config('paths do not cover every permitted master-to-region access') unless seen_paths.keys.sort == expected_paths
end

islands = map_value(config.fetch('islands', {}), 'islands')
island_data = islands.map do |name, island|
  map_value(island, "island #{name}")
  protocol = island['protocol'].to_s
  target = name_value(island['target'], "island #{name}.target")
  fail_config("island #{name} has unsupported protocol #{protocol}") unless %w[apb3 apb4].include?(protocol)
  fail_config("island #{name} target #{target} is undefined") unless target_set[target]
  fail_config("island #{name} protocol mismatch") unless targets[target]['protocol'].to_s == protocol
  domain = island['clock_domain'].to_s
  fail_config("island #{name} refers to unknown clock_domain #{domain}") unless known_domains.include?(domain)
  peripherals = array_value(island.fetch('peripherals', []), "island #{name}.peripherals")
  windows = array_value(island.fetch('windows', []), "island #{name}.windows").map.with_index do |window, window_index|
    map_value(window, "island #{name}.windows[#{window_index}]")
    start_addr = integer(window['start'], "island #{name}.windows[#{window_index}].start")
    end_addr = integer(window['end'], "island #{name}.windows[#{window_index}].end")
    fail_config("island #{name}.windows[#{window_index}] has invalid range") unless start_addr >= 0 && start_addr < end_addr && end_addr <= (1 << address_width)
    { start: start_addr, end: end_addr }
  end
  { name: name.to_s, protocol: protocol, target: target, clock_domain: domain,
    peripherals: peripherals.map(&:to_s), windows: windows }
end

peripheral_data = array_value(config.fetch('peripherals', []), 'peripherals').map.with_index do |peripheral, index|
  map_value(peripheral, "peripheral[#{index}]")
  name = name_value(peripheral['name'], 'peripheral.name')
  island = name_value(peripheral['island'], "peripheral #{name}.island")
  island_entry = island_data.find { |entry| entry[:name] == island }
  fail_config("peripheral #{name} refers to unknown island #{island}") unless island_entry
  region = region_data.find { |entry| entry[:name] == name }
  fail_config("peripheral #{name} must have a matching region") unless region
  fail_config("peripheral #{name} region target does not match island #{island}") unless
    region[:target] == island_entry[:target]
  start_addr = integer(peripheral['start'], "peripheral #{name}.start")
  end_addr = integer(peripheral['end'], "peripheral #{name}.end")
  fail_config("peripheral #{name} range does not match region") unless start_addr == region[:start] && end_addr == region[:end]
  irq = integer(peripheral.fetch('irq', 0), "peripheral #{name}.irq")
  fail_config("peripheral #{name} irq must be non-negative") if irq.negative?
  fail_config("peripheral #{name} is not listed by island #{island}") unless island_entry[:peripherals].include?(name)
  unless island_entry[:windows].empty?
    covered = island_entry[:windows].any? { |window| start_addr >= window[:start] && end_addr <= window[:end] }
    fail_config("peripheral #{name} is outside island #{island} windows") unless covered
  end
  aliases = array_value(peripheral.fetch('aliases', []), "peripheral #{name}.aliases").map.with_index do |alias_entry, alias_index|
    map_value(alias_entry, "peripheral #{name}.aliases[#{alias_index}]")
    alias_name = name_value(alias_entry['name'], "peripheral #{name}.aliases[#{alias_index}].name")
    fail_config("peripheral #{name} alias must have a distinct name") if alias_name == name
    alias_region = region_data.find { |entry| entry[:name] == alias_name }
    fail_config("peripheral #{name} alias #{alias_name} must have a matching region") unless alias_region
    fail_config("peripheral #{name} alias #{alias_name} region target does not match island #{island}") unless
      alias_region[:target] == island_entry[:target]
    alias_start = integer(alias_entry['start'], "peripheral #{name} alias #{alias_name}.start")
    alias_end = integer(alias_entry['end'], "peripheral #{name} alias #{alias_name}.end")
    fail_config("peripheral #{name} alias #{alias_name} range does not match region") unless
      alias_start == alias_region[:start] && alias_end == alias_region[:end]
    unless island_entry[:windows].empty?
      alias_covered = island_entry[:windows].any? do |window|
        alias_start >= window[:start] && alias_end <= window[:end]
      end
      fail_config("peripheral #{name} alias #{alias_name} is outside island #{island} windows") unless alias_covered
    end
    { name: alias_name, start: alias_start, end: alias_end }
  end
  { name: name, island: island, start: start_addr, end: end_addr, aliases: aliases, irq: irq }
end
irq_values = peripheral_data.map { |entry| entry[:irq] }.reject(&:zero?)
fail_config('peripheral IRQ numbers must be unique') unless irq_values.uniq.length == irq_values.length

peripheral_names = peripheral_data.map { |entry| entry[:name] }
interrupt_data = peripheral_data.filter_map do |entry|
  next if entry[:irq].zero?

  { name: entry[:name], source: entry[:irq], owner: entry[:name], clock_domain: nil, plic_target: 'machine_external' }
end
explicit_interrupts = array_value(config.fetch('interrupts', []), 'interrupts')
explicit_interrupts.each_with_index do |interrupt, index|
  map_value(interrupt, "interrupt[#{index}]")
  name = name_value(interrupt['name'], "interrupt[#{index}].name")
  source = integer(interrupt['source'], "interrupt #{name}.source")
  fail_config("interrupt #{name}.source must be positive") unless source.positive?
  owner = name_value(interrupt['owner'], "interrupt #{name}.owner")
  fail_config("interrupt #{name} owner #{owner} is undefined") unless region_names.include?(owner) || peripheral_names.include?(owner)
  domain = interrupt['clock_domain'].to_s
  fail_config("interrupt #{name} refers to unknown clock_domain #{domain}") unless known_domains.include?(domain)
  plic_target = interrupt.fetch('plic_target', 'machine_external').to_s
  fail_config("interrupt #{name} has unsupported plic_target #{plic_target}") unless %w[machine_external supervisor_external].include?(plic_target)
  sync_chain = array_value(interrupt.fetch('sync_chain', []), "interrupt #{name}.sync_chain").map do |stage|
    name_value(stage, "interrupt #{name}.sync_chain stage")
  end

  interrupt_data << { name: name, source: source, owner: owner, clock_domain: domain,
                      plic_target: plic_target, sync_chain: sync_chain }
end
interrupt_names = interrupt_data.map { |entry| entry[:name] }
interrupt_sources = interrupt_data.map { |entry| entry[:source] }
fail_config('interrupt names must be unique') unless interrupt_names.uniq.length == interrupt_names.length
fail_config('PLIC interrupt source numbers must be unique') unless interrupt_sources.uniq.length == interrupt_sources.length

# Backend structural invariants belong to semantic validation so --check and
# full generation reject the same topology before any RTL is emitted.
if backend == 'composition'
  required_masters = %w[core debug dma0]
  required_targets = %w[dsram sdram ahb_window apb_sys apb_slow]
  fail_config('composition backend requires the core/debug/dma0 master set') unless
    master_names.sort == required_masters.sort
  fail_config('composition backend requires the dsram/sdram/ahb_window/apb_sys/apb_slow target set') unless
    target_names.sort == required_targets.sort
  fail_config('composition backend requires AXI64/AXI32/AHB-Lite ingress protocols') unless
    required_masters.map { |name| masters.fetch(master_names.index(name))['protocol'].to_s } == %w[axi4 axi4 ahb_lite] &&
      required_masters.map { |name| integer(masters.fetch(master_names.index(name))['data_width'], 'composition master width') } == [64, 32, 32]
  fail_config('composition backend requires AXI32/AXI64/AHB32/APB4/APB3 target contracts') unless
    required_targets.map { |name| [targets.fetch(name)['protocol'].to_s,
                                   integer(targets.fetch(name)['data_width'], "target #{name}.data_width")] } ==
      [['axi4', 32], ['axi4', 64], ['ahb_lite', 32], ['apb4', 32], ['apb3', 32]]
  required_target_id_width = local_id_width + (masters.length - 1).bit_length
  fail_config("composition fabric.target_id_width must be #{required_target_id_width} for #{masters.length} masters") unless
    target_id_width == required_target_id_width
end
if backend == 'generic_fabric'
  fail_config('generic fabric planner supports at most 8 masters') if masters.length > 8
  fail_config('generic fabric planner supports at most 16 targets') if targets.length > 16
  fail_config('generic fabric planner supports at most 32 regions') if region_data.length > 32
  required_target_id_width = local_id_width + (masters.length - 1).bit_length
  fail_config("generic_fabric fabric.target_id_width must be #{required_target_id_width} for #{masters.length} masters") unless
    target_id_width == required_target_id_width
  masters.each_with_index do |master, index|
    fail_config("generic_fabric master #{master_names[index]} must already be normalized AXI#{fabric_width}/ID#{local_id_width}") unless
      master['protocol'].to_s == 'axi4' &&
      integer(master['data_width'], "master #{master_names[index]}.data_width") == fabric_width &&
      integer(master['id_width'], "master #{master_names[index]}.id_width") == local_id_width
  end
  targets.each do |name, target|
    fail_config("generic_fabric target #{name} must expose normalized AXI#{fabric_width}/ID#{target_id_width}") unless
      target['protocol'].to_s == 'axi4' &&
      integer(target['data_width'], "target #{name}.data_width") == fabric_width &&
      integer(target['id_width'], "target #{name}.id_width") == target_id_width
  end
end
if backend == 'typed_fabric'
  fail_config('typed fabric planner requires adapter_catalog') unless adapter_catalog
  fail_config('typed fabric planner supports at most 8 masters') if masters.length > 8
  fail_config('typed fabric planner supports at most 16 targets') if targets.length > 16
  fail_config('typed fabric planner supports at most 32 regions') if region_data.length > 32
  required_target_id_width = local_id_width + (masters.length - 1).bit_length
  fail_config("typed_fabric fabric.target_id_width must be #{required_target_id_width} for #{masters.length} masters") unless
    target_id_width == required_target_id_width
end

# Integration profiles are deliberately declarative.  Validate their
# cross-references against the selected topology here, while leaving external
# source roots unresolved until the authorized Vivado/XSim environment is
# explicitly supplied by a later backend.
integration_profiles = ip_manifests.filter_map do |manifest|
  next unless manifest[:integration_profile]

  profile = manifest[:integration_profile]
  declared_target_bindings = ip_manifests.reject { |entry| entry[:integration_profile] }
                                  .flat_map { |entry| entry[:target_bindings] }
  profile[:target_bindings].each do |binding|
    target = targets[binding[:target]]
    fail_config("integration profile #{manifest[:name]} binds undefined target #{binding[:target]}") unless target
    fail_config("integration profile #{manifest[:name]} target #{binding[:target]} protocol mismatch") unless target['protocol'].to_s == binding[:protocol]
    fail_config("integration profile #{manifest[:name]} target #{binding[:target]} width mismatch") unless integer(target['data_width'], "target #{binding[:target]}.data_width") == binding[:data_width]
    fail_config("integration profile #{manifest[:name]} target #{binding[:target]} clock mismatch") unless target['clock_domain'].to_s == binding[:clock_domain]
    fail_config("integration profile #{manifest[:name]} target #{binding[:target]} reset signal is not declared") unless clock_domains.values.any? { |domain| domain['reset'].to_s == binding[:reset_signal] }
    declared = declared_target_bindings.find { |entry| entry[:target] == binding[:target] }
    if declared
      fail_config("integration profile #{manifest[:name]} target #{binding[:target]} fabric port mismatch") unless declared[:fabric_port] == binding[:fabric_port]
      fail_config("integration profile #{manifest[:name]} target #{binding[:target]} fabric index mismatch") unless declared[:fabric_index] == binding[:fabric_index]
    end
  end
  profile[:irq_bindings].each do |binding|
    interrupt = interrupt_data.find { |entry| entry[:source] == binding[:source] }
    fail_config("integration profile #{manifest[:name]} IRQ #{binding[:name]} source #{binding[:source]} is not declared") unless interrupt
    fail_config("integration profile #{manifest[:name]} IRQ #{binding[:name]} owner mismatch") unless interrupt[:owner] == binding[:owner]
    fail_config("integration profile #{manifest[:name]} IRQ #{binding[:name]} clock mismatch") unless interrupt[:clock_domain] == binding[:clock_domain]
    fail_config("integration profile #{manifest[:name]} IRQ #{binding[:name]} PLIC target mismatch") unless interrupt[:plic_target] == binding[:plic_target]
  end
  profile[:clock_reset_bindings].each do |binding|
    domain = clock_domains[binding[:domain]]
    fail_config("integration profile #{manifest[:name]} clock domain #{binding[:domain]} is not declared") unless domain
    fail_config("integration profile #{manifest[:name]} clock #{binding[:domain]} mismatch") unless domain['clock'].to_s == binding[:clock]
    fail_config("integration profile #{manifest[:name]} reset #{binding[:domain]} mismatch") unless domain['reset'].to_s == binding[:reset]
    fail_config("integration profile #{manifest[:name]} clock source #{binding[:domain]} mismatch") unless domain.fetch('source', '').to_s == binding[:source]
  end
  profile[:clock_constraints].each do |binding|
    fail_config("integration profile #{manifest[:name]} clock constraint #{binding[:domain]} is not declared") unless profile[:clock_reset_bindings].any? { |clock| clock[:domain] == binding[:domain] }
  end
  profile
end
resolved_integration_profiles = options[:resolve_profile] ? resolve_integration_profiles(ROOT, integration_profiles) : []

software = map_value(config.fetch('software'), 'software')
software_paths = [software['linker'], software['startup'], *array_value(software.fetch('sources', []), 'software.sources')]
software_paths = [] if backend == 'topology_only' && (software.keys - ['image_base']).empty?
software_paths = software_paths.map { |path| relative_path(path) }
image_base = integer(software.fetch('image_base'), 'software.image_base')
image_region = region_data.find { |entry| image_base >= entry[:start] && image_base < entry[:end] }
fail_config(format('software.image_base 0x%08x is not contained in a region', image_base)) unless image_region
filelists = map_value(config.fetch('filelists', {}), 'filelists')
integration_sources = array_value(filelists.fetch('integration', []), 'filelists.integration').map { |path| relative_path(path) }
configuration_inputs = array_value(config.fetch('configuration_inputs', []), 'configuration_inputs').map do |path|
  value = relative_path(path)
  source_aliases.fetch(value, value)
end
source_project_schema = integer(
  config.dig('project_resolution', 'project_schema') || schema,
  'project_resolution.project_schema'
)
emit_analysis_synthesis = source_project_schema == 2 && !master_implementations.empty? &&
  master_implementations.all? { |implementation| implementation.fetch('modes').include?('synthesis') }
source_inventory_modes = emit_analysis_synthesis ? (provider_modes + ['synthesis']).uniq : provider_modes
# A pure topology has no implementation or management register block.
use_cfg = backend != 'topology_only' || config.dig('features', 'runtime_config', 'enabled') == true
fail_config('the selected backend needs an external configuration ABI') if use_cfg && !File.file?(CFG_ABI_PATH)
source_inventory = SocgenSourceInventory.build(
  root: ROOT, software_paths: software_paths, integration_sources: integration_sources,
  config_sources: config_source_paths, ip_manifests: ip_manifests,
  master_implementations: master_implementations, provider_modes: source_inventory_modes,
  configuration_inputs: configuration_inputs, generator_components: active_generator_components,
  reference_map: reference_map_path, adapter_catalog: adapter_catalog_path,
  source_overrides: source_overrides,
  extra_sources: use_cfg ? ['tools/socgen/artifacts/generate_cfg_abi.rb', 'soc/ip/registers/ocn_cfg_registers.yaml'] : []
)
all_sources = source_inventory.fetch('paths')

cfg_abi = SocgenCfgAbi.load(CFG_ABI_PATH) if use_cfg
normalized = {
  'schema' => schema,
  'name' => config_name,
  'backend' => backend,
  'config_sources' => config_source_paths,
  'adapter_catalog' => adapter_catalog_path,
  'provider_modes' => provider_modes,
  'master_implementations' => master_implementations,
  'path_planning' => path_planning,
  'project_resolution' => stringify_keys(config.fetch('project_resolution', {})),
  'features' => {
    'cdc' => {
      'clock_ratios' => clock_ratios,
      'random_phase' => random_phase,
      'reset_matrix' => reset_matrix,
      'fifo_states' => fifo_states
    },
    'qos' => {
      'enabled' => qos_enabled,
      'policy' => qos_policy,
      'levels' => qos_levels,
      'aging_cycles' => qos_aging_cycles,
      'runtime_config' => qos_runtime_config
    },
    'runtime_config' => stringify_keys(runtime_config_features)
  },
  'platform' => platform,
  'fabric' => fabric,
  'masters' => masters,
  'targets' => targets,
  'bridges' => bridge_data,
  'regions' => region_data,
  'paths' => path_data,
  'islands' => island_data,
  'peripherals' => peripheral_data,
  'interrupts' => interrupt_data,
  'clock_domains' => clock_domains,
  'ip_manifests' => ip_manifests.map do |manifest|
    entry = {
      'name' => manifest[:name], 'path' => manifest[:path], 'kind' => manifest[:kind],
      'interfaces' => manifest[:interfaces], 'clocks' => manifest[:clocks], 'resets' => manifest[:resets],
      'sources' => manifest[:sources],
      'provider_classes' => manifest.fetch(:provider_classes, []).map { |provider| stringify_keys(provider) },
      'target_bindings' => manifest[:target_bindings].map do |binding|
        { 'target' => binding[:target], 'protocol' => binding[:protocol],
          'data_width' => binding[:data_width], 'clock_domain' => binding[:clock_domain],
          'fabric_port' => binding[:fabric_port], 'fabric_index' => binding[:fabric_index],
          'instance_module' => binding[:instance_module], 'integration_owner' => binding[:integration_owner],
          'capabilities' => binding[:capabilities] ? stringify_keys(binding[:capabilities]) : nil }
      end
    }
    entry['include_dirs'] = manifest[:include_dirs] unless manifest.fetch(:include_dirs, []).empty?
    entry['profile_dependencies'] = manifest[:profile_dependencies] if manifest[:profile_dependencies]
    entry['integration_profile'] = manifest[:integration_profile] if manifest[:integration_profile]
    if manifest[:master_implementation]
      implementation = manifest[:master_implementation].reject { |key, _value| key == :root }
      entry['master_implementation'] = stringify_keys(implementation)
    end
    entry
  end,
  'software' => software,
  'configuration_abi' => cfg_abi ? {
    'schema' => cfg_abi.schema, 'address_width' => cfg_abi.address_width,
    'data_width' => cfg_abi.data_width, 'id_value' => cfg_abi.id_value,
    'version_value' => cfg_abi.version_value, 'registers' => cfg_abi.registers,
    'fields' => cfg_abi.fields
  } : {},
  'filelists' => { 'integration' => integration_sources }
}
normalized['integration_profile_resolution'] = resolved_integration_profiles
normalized['reference_map'] = reference_map_path if reference_map_path
resolved_model = SocgenCompiler::ResolveStage.call(normalized, input: compiler_input)
normalized = resolved_model.normalized

if options[:check]
  puts "SOCGEN_CHECK_PASS config=#{config_name} masters=#{masters.length} targets=#{targets.length} regions=#{regions.length} sources=#{all_sources.length}"
  exit 0
end

out_dir = File.expand_path(options[:out] || File.join(ROOT, 'build', 'socgen', config_name), Dir.pwd)
SocgenCompiler::PublishStage.prepare(out_dir)
generated_dir = File.join(out_dir, 'generated')
SocgenCompiler::PublishStage.prepare(generated_dir)
if input_kind == 'project_spec'
  SocgenCompiler::PublishStage.write(
    File.join(out_dir, 'project.yaml'), File.binread(config_path)
  )
end
if allocation_lock_path
  SocgenCompiler::PublishStage.write(
    File.join(out_dir, 'allocation_lock.yaml'), File.binread(allocation_lock_path)
  )
end

config_digest = Digest::SHA256.hexdigest(yaml_dump(normalized))
generator_digest = generator_digest(active_generator_components)
git_commit = begin
  revision, status = Open3.capture2e('git', '-C', ROOT, 'rev-parse', 'HEAD')
  status.success? ? revision.strip : 'unknown'
rescue Errno::ENOENT
  'unknown'
end
verilator_version = begin
  version, status = Open3.capture2e('verilator', '--version')
  status.success? ? version.lines.first.to_s.strip : 'not_found'
rescue Errno::ENOENT
  'not_found'
end
relative_inputs = source_inventory.fetch('digests').to_a

header_name = "#{config_name}.h"
irq_header_name = "#{config_name}_irq.h"
linker_fragment_name = "#{config_name}_memory.ldh"
linker_script_name = "#{config_name}_linker.ld"
dts_name = "#{config_name}.dtsi"
cfg_driver_header_name = "#{config_name}_ocn_cfg.h"
cfg_driver_source_name = "#{config_name}_ocn_cfg.c"

# Typed target-slot boundary. This is a port-level contract, not a third-party
# target implementation: providers remain owned by the integration backend.
wrapper_name = nil
extra_wrapper_names = []

# The normalized fabric template is the reusable center of the generic
# planner. Protocol/width adapters stay at the generated boundary; this module
# only consumes uniform fabric-width AXI interfaces and therefore scales with
# the IR counts instead of a hand-maintained list of endpoint names.
fabric_plan_name = nil
fabric_plan = nil
planning = SocgenCompiler::PlanningResult.new(model: resolved_model)
resolved_ir = nil
fabric_template_name = nil
fabric_template_smoke_name = nil
typed_chain_smoke_name = nil
typed_chain_wrapper_names = []
project_provider_design_names = []
project_provider_simulation_names = []
project_provider_simulation_sources = []
project_provider_artifact_names = []
if %w[composition generic_fabric typed_fabric].include?(backend)
  fabric_plan_name = 'fabric_plan.yaml'
  begin
    planning = SocgenCompiler::PlanStage.call(
      model: resolved_model, adapter_catalog: adapter_catalog,
      runtime_iterations: runtime_iterations,
      typed_runtime: verification.fetch('typed_runtime', backend == 'typed_fabric') == true,
      runtime_profile: runtime_profile
    )
    fabric_plan = planning.fabric_plan
  rescue SocgenTopologyPlanner::Error => error
    fail_config("topology planning failed: #{error.message}", code: 'SOCGEN-E410')
  end
  SocgenCompiler::PublishStage.write(File.join(generated_dir, fabric_plan_name), yaml_dump(fabric_plan))
  begin
    resolved_ir = SocgenCompiler::IrBuildStage.call(planning: planning)
  rescue SocgenIR::Error => error
    fail_config("resolved IR mismatch: #{error.message}")
  end

end
unless resolved_ir
  begin
    resolved_ir = SocgenCompiler::IrBuildStage.call(planning: planning)
  rescue SocgenIR::Error => error
    fail_config("resolved IR mismatch: #{error.message}")
  end
end
structural_emission = SocgenStructuralEmissionService.call(
  resolved_ir,
  fabric_backend: fabric_emission_enabled,
  emit_typed_chain: !adapter_catalog.nil?
)
resolved_ir = structural_emission.fetch('resolved_ir')
structural_emission.fetch('files').each do |name, contents|
  SocgenCompiler::PublishStage.write(File.join(generated_dir, name), contents)
end
structural_names = structural_emission.fetch('names')
typed_chain_smoke_name = structural_names['typed_chain_smoke_name']
typed_chain_wrapper_names.concat(structural_names.fetch('typed_chain_wrapper_names'))
project_provider_design_names.concat(structural_names.fetch('project_provider_design_names'))
project_provider_simulation_names.concat(structural_names.fetch('project_provider_simulation_names'))
project_provider_simulation_sources.concat(structural_names.fetch('project_provider_simulation_sources'))
project_provider_artifact_names.concat(structural_names.fetch('project_provider_artifact_names'))
fabric_template_name = structural_names['fabric_template_name']
fabric_template_smoke_name = structural_names['fabric_template_smoke_name']
package_name = structural_names.fetch('package_name')
smoke_name = structural_names.fetch('smoke_name')
wiring_name = structural_names.fetch('wiring_name')
instance_contract_name = structural_names.fetch('instance_contract_name')
control_contract_name = structural_names.fetch('control_contract_name')
profile_clock_constraint_name = structural_names.fetch('profile_clock_constraint_name')
profile_contract_name = structural_names.fetch('profile_contract_name')
profile_resolution_name = structural_names.fetch('profile_resolution_name')
profile_resolution_filelist_name = structural_names.fetch('profile_resolution_filelist_name')
profile_synthesis_filelist_name = structural_names.fetch('profile_synthesis_filelist_name')
vivado_synthesis_resolved_filelist_name = nil
target_port_contract_name = structural_names.fetch('target_port_contract_name')
integration_shell_name = structural_names.fetch('integration_shell_name')
target_port_connections = structural_names.fetch('target_port_connections')
design_top_name = structural_names['design_top_name']
extra_wrapper_names.concat(typed_chain_wrapper_names)
extra_wrapper_names.concat(project_provider_design_names + project_provider_simulation_names)
extra_wrapper_names << fabric_template_name if fabric_template_name
extra_wrapper_names << control_contract_name
extra_wrapper_names.concat([target_port_contract_name, integration_shell_name])
extra_wrapper_names.concat(structural_names.fetch('composition_file_names'))


unless resolved_ir
  begin
    resolved_ir = SocgenCompiler::IrBuildStage.call(planning: planning)
  rescue SocgenIR::Error => error
    fail_config("resolved IR mismatch: #{error.message}")
  end
end

software_output_names = []
artifact_emission = SocgenArtifactEmissionService.call(resolved_ir)
software_outputs = artifact_emission.fetch('software')
software_output_names = software_outputs.keys.sort
software_outputs.each do |name, contents|
  SocgenCompiler::PublishStage.write(File.join(generated_dir, name), contents)
end
unified_manifest_names = []
unified_manifests = artifact_emission.fetch('unified_manifest')
unified_manifest_names = unified_manifests.keys.sort
unified_manifests.each do |name, contents|
  SocgenCompiler::PublishStage.write(File.join(generated_dir, name), contents)
end
artifact_emission.fetch('report').each do |name, contents|
  SocgenCompiler::PublishStage.write(File.join(generated_dir, name), contents)
end
platform_outputs = artifact_emission.fetch('platform')
platform_outputs.each do |name, contents|
  path = File.join(out_dir, name)
  SocgenCompiler::PublishStage.write(path, contents.is_a?(String) ? contents : yaml_dump(contents))
end
unless platform_outputs.empty?
  SocgenCompiler::PublishStage.write(
    File.join(out_dir, 'platform.f'), platform_outputs.keys.grep(/\.sv\z/).join("\n") + "\n"
  )
end
resolved_ir_name = 'resolved_ir.yaml'
resolved_ir_path = File.join(out_dir, resolved_ir_name)

wrapper_filelist = (extra_wrapper_names + [wrapper_name]).compact.map { |name| "generated/#{name}" }
manifest_rows = []
manifest_rows << ['config', 'name', config_name]
manifest_rows << ['config', 'schema', schema]
manifest_rows << ['config', 'sha256', config_digest]
manifest_rows << ['generator', 'source_sha256', generator_digest]
ip_manifests.each { |manifest| manifest[:sources].each { |source| manifest_rows << ['ip_source', "#{manifest[:name]}:#{source}", sha256(File.join(ROOT, source))] } }
ip_manifests.each { |manifest| manifest_rows << ['ip_manifest', manifest[:name], manifest[:path]] }
master_implementations.each do |implementation|
  manifest_rows << ['master_implementation', implementation.fetch('master'), implementation.fetch('provider')]
  source_inventory_modes.each do |mode|
    implementation.fetch('sources').fetch(mode).each do |source|
      manifest_rows << ['master_source', "#{implementation.fetch('master')}:#{mode}:#{source}",
                        sha256(File.join(ROOT, source))]
    end
    implementation.fetch('defines').fetch(mode).each do |define|
      manifest_rows << ['master_define', "#{implementation.fetch('master')}:#{mode}", define]
    end
  end
end
manifest_rows << ['topology', 'masters', masters.length]
manifest_rows << ['topology', 'targets', targets.length]
manifest_rows << ['topology', 'regions', region_data.length]
manifest_rows << ['topology', 'bridges', bridge_data.length]
manifest_rows << ['topology', 'paths', path_data.length]
manifest_rows << ['topology', 'interrupts', interrupt_data.length]
relative_inputs.each { |path, digest| manifest_rows << ['source', path, digest] }
manifest_rows << ['generated', 'package', "generated/#{config_name}_pkg.sv"]
manifest_rows << ['generated', 'smoke', "generated/#{config_name}_smoke.sv"]
manifest_rows << ['generated', 'header', "generated/#{config_name}.h"]
manifest_rows << ['generated', 'irq_header', "generated/#{irq_header_name}"]
manifest_rows << ['generated', 'linker_fragment', "generated/#{linker_fragment_name}"]
manifest_rows << ['generated', 'linker_script', "generated/#{linker_script_name}"]
manifest_rows << ['generated', 'device_tree', "generated/#{dts_name}"]
manifest_rows << ['generated', 'cfg_driver_header', "generated/#{cfg_driver_header_name}"] if use_cfg
manifest_rows << ['generated', 'cfg_driver_source', "generated/#{cfg_driver_source_name}"] if use_cfg
%w[
  socgen_platform.h socgen_irqs.h socgen_linker.ld
  socgen_devices.h socgen_devices.c socgen_test_registry.h socgen_test_registry.c
  build_contract.yaml simulation_contract.yaml
].each do |name|
  manifest_rows << ['generated', 'project_software_contract', "generated/#{name}"] if software_output_names.include?(name)
end
unified_manifest_names.each do |name|
  manifest_rows << ['generated', 'unified_manifest', "generated/#{name}"]
end
manifest_rows << ['generated', 'resolved_ir', resolved_ir_name]
platform_outputs.each_key { |path| manifest_rows << ['generated', 'platform', path] }
manifest_rows << ['generated', 'platform_filelist', 'platform.f'] unless platform_outputs.empty?
manifest_rows << ['generated', 'address_map', 'generated/address_map.csv']
manifest_rows << ['generated', 'performance_contract', 'generated/performance_contract.csv']
manifest_rows << ['generated', 'target_contract', 'generated/target_contract.csv']
manifest_rows << ['generated', 'provider_capability', 'generated/provider_capability.csv']
manifest_rows << ['generated', 'interrupt_map', 'generated/interrupt_map.csv']
manifest_rows << ['generated', 'clock_reset_map', 'generated/clock_reset_map.csv']
manifest_rows << ['generated', 'feature_contract', 'generated/feature_contract.csv']
manifest_rows << ['generated', 'control_binding_map', 'generated/control_binding_map.csv']
manifest_rows << ['generated', 'integration_binding_map', 'generated/integration_binding_map.csv']
manifest_rows << ['generated', 'fabric_plan', "generated/#{fabric_plan_name}"] if fabric_plan_name
manifest_rows << ['generated', 'fabric_template_smoke', "generated/#{fabric_template_smoke_name}"] if fabric_template_smoke_name
manifest_rows << ['generated', 'typed_chain_smoke', "generated/#{typed_chain_smoke_name}"] if typed_chain_smoke_name
manifest_rows << ['generated', 'profile_clocks', "generated/#{profile_clock_constraint_name}"] if profile_clock_constraint_name
manifest_rows << ['generated', 'integration_profile', "generated/#{profile_contract_name}"] if profile_contract_name
manifest_rows << ['generated', 'integration_profile_resolution', "generated/#{profile_resolution_name}"] if profile_resolution_name
manifest_rows << ['generated', 'integration_profile_resolved_filelist', "generated/#{profile_resolution_filelist_name}"] if profile_resolution_filelist_name
manifest_rows << ['generated', 'wiring_contract', "generated/#{wiring_name}"]
manifest_rows << ['generated', 'target_instance_contract', "generated/#{instance_contract_name}"]
manifest_rows << ['generated', 'control_binding_contract', "generated/#{control_contract_name}"]
manifest_rows << ['generated', 'target_port_contract', "generated/#{target_port_contract_name}"]
wrapper_filelist.each { |path| manifest_rows << ['generated', 'wrapper', path] }
master_implementations.each do |implementation|
  implementation.fetch('configuration', nil)&.fetch('files')&.each do |name|
    manifest_rows << ['generated', 'core_configuration', "generated/#{name}"]
  end
end
SocgenCompiler::PublishStage.write(
  File.join(out_dir, 'manifest.tsv'), manifest_rows.map { |row| row.join("\t") }.join("\n") + "\n"
)

source_manifest = relative_inputs.map { |path, digest| "#{digest}  #{path}" }
SocgenCompiler::PublishStage.write(File.join(out_dir, 'source_manifest.sha256'),
                                   source_manifest.join("\n") + "\n")

begin
  source_closure = SocgenSourceClosurePlanner.plan(
    root: ROOT, out_dir: out_dir, backend: backend, ip_manifests: ip_manifests,
    master_implementations: master_implementations,
    provider_modes: provider_modes,
    emit_analysis_synthesis: emit_analysis_synthesis,
    integration_sources: integration_sources, wrapper_filelist: wrapper_filelist,
    typed_chain_wrapper_names: typed_chain_wrapper_names,
    project_provider_design_names: project_provider_design_names,
    project_provider_simulation_names: project_provider_simulation_names,
    project_provider_simulation_sources: project_provider_simulation_sources,
    runtime_config_enabled: runtime_config_features.fetch('enabled', false) == true,
    profile_resolution_filelist: structural_names['profile_resolution_filelist'],
    profile_synthesis_filelist: structural_names['profile_synthesis_filelist'],
    names: {
      package: package_name, wiring: wiring_name, instance_contract: instance_contract_name,
      control_contract: control_contract_name, integration_shell: integration_shell_name,
      smoke: smoke_name, target_port_contract: target_port_contract_name,
      fabric_template: fabric_template_name, fabric_template_smoke: fabric_template_smoke_name,
      typed_chain_smoke: typed_chain_smoke_name, wrapper: wrapper_name,
      design_top: design_top_name
    }
  )
rescue SocgenSourceClosurePlanner::Error => error
  fail_config("source-closure planning failed: #{error.message}", code: 'SOCGEN-E525')
end
filelist_contract = source_closure.fetch('filelists')
closure_metadata = source_closure.fetch('metadata')
verilator_fabric_filelist = closure_metadata.fetch('verilator_fabric_filelist_name')
vivado_resolved_filelist_name = closure_metadata.fetch('vivado_resolved_filelist_name')
vivado_synthesis_resolved_filelist_name =
  closure_metadata.fetch('vivado_synthesis_resolved_filelist_name')
# Source-closure planning above determines selection and compile order. Freeze
# those decisions into the final IR before the filelist emitter materializes
# them, so saved IR can replay without provider/config inputs.
resolved_document = Marshal.load(Marshal.dump(resolved_ir))
resolved_document['filelists'] = filelist_contract
resolved_ir = SocgenResolvedIR.build(resolved_document)
begin
  fabric_budget = SocgenFabricBudget.build(resolved_ir)
rescue SocgenDiagnostics::Error => error
  fail_config(error.message, code: error.code, context: error.context, hint: error.hint)
end
fabric_budget_yaml = 'fabric_budget.yaml'
fabric_budget_markdown = 'fabric_budget.md'
SocgenCompiler::PublishStage.write(File.join(generated_dir, fabric_budget_yaml), yaml_dump(fabric_budget))
SocgenCompiler::PublishStage.write(File.join(generated_dir, fabric_budget_markdown),
                                   SocgenFabricBudget.render_markdown(fabric_budget))
begin
  SocgenCompiler::EmitStage.call('filelist', resolved_ir) do |ir|
    SocgenFilelistEmitter.emit(ir)
  end.payload.each do |name, contents|
    path = File.join(out_dir, name)
    SocgenCompiler::PublishStage.write(path, contents)
  end
rescue SocgenFilelistEmitter::Error => error
  fail_config("filelist emission failed: #{error.message}", code: 'SOCGEN-E520')
end
SocgenCompiler::PublishStage.write(resolved_ir_path, SocgenResolvedIR.dump(resolved_ir))
begin
  reloaded_resolved_ir = SocgenResolvedIR.load(resolved_ir_path)
rescue SocgenResolvedIR::Error => error
  fail_config("resolved IR serialization failed: #{error.message}", code: 'SOCGEN-E420')
end
fail_config('resolved IR round-trip changed the document', code: 'SOCGEN-E420') unless
  reloaded_resolved_ir == resolved_ir

if vivado_resolved_filelist_name
  manifest_rows << ['generated', 'vivado_resolved_filelist', vivado_resolved_filelist_name]
end
manifest_rows << ['generated', 'smoke_filelist', 'smoke.f']
manifest_rows << ['generated', 'fabric_budget', "generated/#{fabric_budget_yaml}"]
manifest_rows << ['generated', 'fabric_budget_report', "generated/#{fabric_budget_markdown}"]
manifest_rows << ['generated', 'integration_profile_synthesis_filelist', "generated/#{profile_synthesis_filelist_name}"] if profile_synthesis_filelist_name
manifest_rows << ['generated', 'vivado_synthesis_resolved_filelist', vivado_synthesis_resolved_filelist_name] if vivado_synthesis_resolved_filelist_name
SocgenCompiler::PublishStage.write(
  File.join(out_dir, 'manifest.tsv'), manifest_rows.map { |row| row.join("\t") }.join("\n") + "\n"
)

lock = {
  'lock_schema' => 1,
  'config' => config_name,
  'config_path' => config_path.delete_prefix("#{ROOT}/"),
  'input_kind' => input_kind,
  'config_sha256' => config_digest,
  'generator_profile' => active_generator_profile,
  'generator_sha256' => generator_digest,
  'generator_sources' => active_generator_components.to_h { |path| [path, sha256(File.join(ROOT, path))] },
  'git_commit' => git_commit,
  'ruby' => RUBY_VERSION,
  'tool_versions' => {
    'verilator' => verilator_version,
    'vivado_profile' => ENV.fetch('VIVADO_VERSION', 'not_invoked')
  },
  'environment' => {
    'project_memory_limit_gib' => ENV.fetch('PROJECT_MEMORY_LIMIT_GIB', '512'),
    'host_memory_limit_gib' => ENV.fetch('HOST_MEMORY_LIMIT_GIB', '906'),
    'xelab_threads' => ENV.fetch('SOCGEN_XELAB_THREADS', '2')
  },
  'sources' => relative_inputs.to_h,
  'integration_profiles' => stringify_keys(integration_profiles),
  'integration_profile_resolution' => resolved_integration_profiles,
  'outputs' => {}
}
SocgenCompiler::PublishStage.write(File.join(out_dir, 'normalized.yaml'), yaml_dump(normalized))
resolve_arg = options[:resolve_profile] ? ' --resolve-profile' : ''
replay_input_path = config_path.delete_prefix("#{ROOT}/")
direct_replay = if input_kind == 'project_spec'
                  lock_arg = allocation_lock_path ?
                    ' --allocation-lock "$archive_dir/allocation_lock.yaml"' : ''
                  "--project \"$archive_dir/project.yaml\"#{lock_arg}"
                else
                  "--config \"$repo_root/#{replay_input_path}\""
                end
replay = <<~SH
  #!/usr/bin/env bash
  set -euo pipefail
  archive_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
  repo_root="$archive_dir"
  while [[ "$repo_root" != / && ! -f "$repo_root/tools/socgen/socgen.rb" ]]; do
    repo_root=$(dirname "$repo_root")
  done
  [[ -f "$repo_root/tools/socgen/socgen.rb" ]] || { echo "SOCGEN-E424 replay archive is outside a SocGen repository" >&2; exit 1; }
  replay_out=${SOCGEN_REPLAY_OUT:-"$repo_root/build/socgen/#{config_name}_replay"}
  if [[ -f "$archive_dir/project.yaml" && -f "$archive_dir/allocation_lock.yaml" && -f "$archive_dir/resolved_config.yaml" ]]; then
    ruby "$repo_root/tools/socgen/socgen.rb" verify --out "$archive_dir"
  fi
  exec ruby "$repo_root/tools/socgen/socgen.rb" #{direct_replay} --out "$replay_out"#{resolve_arg}
SH
replay_path = File.join(out_dir, 'replay.sh')
SocgenCompiler::PublishStage.write(replay_path, replay, mode: 0o755)

output_paths = [
  'manifest.tsv', 'source_manifest.sha256', 'normalized.yaml', resolved_ir_name, 'smoke.f', 'verilator.f', 'vivado.f', 'replay.sh',
  "generated/#{package_name}", "generated/#{wiring_name}", "generated/#{instance_contract_name}",
  "generated/#{control_contract_name}", "generated/#{smoke_name}", *wrapper_filelist,
  "generated/#{header_name}", "generated/#{irq_header_name}", "generated/#{linker_fragment_name}",
  "generated/#{linker_script_name}", "generated/#{dts_name}",
  'generated/address_map.csv', 'generated/connectivity.csv', 'generated/performance_contract.csv',
  'generated/target_contract.csv', 'generated/provider_capability.csv',
  'generated/interrupt_map.csv', 'generated/clock_reset_map.csv',
  'generated/feature_contract.csv',
  'generated/control_binding_map.csv', 'generated/integration_binding_map.csv'
]
output_paths.concat(["generated/#{fabric_budget_yaml}", "generated/#{fabric_budget_markdown}"])
output_paths.concat(software_output_names.map { |name| "generated/#{name}" })
output_paths.concat(unified_manifest_names.map { |name| "generated/#{name}" })
output_paths.concat(resolved_ir.fetch('filelists').keys)
output_paths.uniq!
output_paths << "generated/#{fabric_plan_name}" if fabric_plan_name
output_paths << "generated/#{fabric_template_smoke_name}" if fabric_template_smoke_name
output_paths << "generated/#{typed_chain_smoke_name}" if typed_chain_smoke_name
output_paths.concat(project_provider_artifact_names.map { |name| "generated/#{name}" })
output_paths << "generated/#{profile_contract_name}" if profile_contract_name
output_paths << "generated/#{profile_resolution_name}" if profile_resolution_name
output_paths << "generated/#{profile_resolution_filelist_name}" if profile_resolution_filelist_name
output_paths << "generated/#{profile_synthesis_filelist_name}" if profile_synthesis_filelist_name
output_paths << "generated/#{profile_clock_constraint_name}" if profile_clock_constraint_name
output_paths << vivado_resolved_filelist_name if vivado_resolved_filelist_name
output_paths << vivado_synthesis_resolved_filelist_name if vivado_synthesis_resolved_filelist_name
output_paths << verilator_fabric_filelist if verilator_fabric_filelist
output_paths.concat(platform_outputs.keys)
output_paths << 'platform.f' unless platform_outputs.empty?
lock['outputs'] = output_paths.to_h { |path| [path, sha256(File.join(out_dir, path))] }
SocgenCompiler::PublishStage.write(File.join(out_dir, 'lock.yaml'), yaml_dump(lock))

puts "SOCGEN_GENERATE_PASS config=#{config_name} out=#{out_dir} hash=#{config_digest}"
rescue Psych::Exception => error
  warn "SOCGEN_CONFIG_ERROR #{error.message.lines.first.strip}"
  exit 2
rescue SocgenError => error
  warn "SOCGEN_CONFIG_ERROR #{error.formatted}"
  exit 2
end
