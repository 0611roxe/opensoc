# frozen_string_literal: true

# Resolve registered IP manifests and integration profiles for the compiler.
# Values and paths use the same diagnostics as the enclosing configuration.
module SocgenManifestLoader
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
end
