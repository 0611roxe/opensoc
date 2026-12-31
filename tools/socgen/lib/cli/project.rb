#!/usr/bin/env ruby
# frozen_string_literal: true

require 'digest'
require 'fileutils'
require 'json'
require 'open3'
require 'optparse'
require 'pathname'
require 'tmpdir'
require 'yaml'
require_relative '../catalog/catalog_loader'
require_relative '../diagnostics'
require_relative '../planning/fabric_budget'
require_relative '../artifacts/compile_cache'
require_relative '../project/project_resolver'
require_relative '../project/project_template'
require_relative '../project/preset_overlay'
require_relative '../project/project_schema_validator'
require_relative 'project_publication'

ROOT = File.expand_path('../../../..', __dir__)
DEFAULT_PROJECT = ENV['SOCGEN_PROJECT']
SOCGEN = File.join(ROOT, 'tools', 'socgen', 'socgen.rb')
SIM_RUNNER = File.join(ROOT, 'tools/socgen/runtime/run_generated_project.sh')
KCONFIG_FRONTEND = File.join(ROOT, 'tools', 'socgen', 'kconfig_socgen.py')
PRESETS = Dir.glob(File.join(ROOT, 'soc/presets/*.yaml')).sort.to_h do |path|
  [File.basename(path, '.yaml'), Pathname.new(path).relative_path_from(Pathname.new(ROOT)).to_s]
end.freeze

module SocgenConfigCLI
  extend SocgenProjectPublication
  module_function

  def run(argv)
    command = argv.shift.to_s
    usage if command.empty? || %w[-h --help help].include?(command)
    case command
    when 'init' then init(argv)
    when 'configure' then configure(argv)
    when 'list-ip' then list_ip(argv)
    when 'add' then add(argv)
    when 'add-alias' then add_alias(argv)
    when 'remove-alias' then remove_alias(argv)
    when 'enable' then set_enabled(argv, true)
    when 'disable' then set_enabled(argv, false)
    when 'set' then set_value(argv)
    when 'validate' then validate(argv)
    when 'resolve' then resolve(argv)
    when 'diff' then diff(argv)
    when 'lock' then lock(argv)
    when 'generate' then generate(argv)
    when 'verify' then verify_command(argv)
    when 'build' then simulation_action(argv, 'build')
    when 'run' then simulation_action(argv, 'run')
    when 'preset' then preset(argv)
    when 'inspect' then inspect_project(argv)
    when 'graph' then graph(argv)
    when 'explain' then explain(argv)
    when 'doctor' then doctor(argv)
    else error("unknown config command #{command}", 'SOCGEN-E423')
    end
  end

  def configure(argv)
    options = { config: File.join(ROOT, 'build', 'socgen', 'kconfig', '.config'), defaults: false }
    parser = OptionParser.new do |p|
      p.banner = 'socgen configure [--config FILE] [--defaults]'
      p.on('--config FILE') { |value| options[:config] = inside_new_path(value) }
      p.on('--defaults') { options[:defaults] = true }
    end
    parser.parse!(argv)
    error('unexpected arguments', 'SOCGEN-E423') unless argv.empty?
    FileUtils.mkdir_p(File.dirname(options.fetch(:config)))
    action = options.fetch(:defaults) ? 'olddefconfig' : 'menuconfig'
    run_inner(['python3', KCONFIG_FRONTEND, '--config', options.fetch(:config), action])
    puts "SOCGEN_CONFIGURE_PASS mode=#{action} config=#{relative(options.fetch(:config))}"
  end


  def inspect_project(argv)
    path_query = nil
    options, parser = graph_options('socgen.rb inspect --project FILE [--lock FILE] [--path MASTER:TARGET]')
    parser.on('--path PATH') { |value| path_query = value }
    parser.parse!(argv)
    finalize_resolution_options(options, argv)
    ir = resolved_ir(options)
    if path_query
      inspect_path(ir, path_query)
      return
    end
    puts "field\tvalue"
    puts "config\t#{ir.fetch('config')}"
    puts "backend\t#{ir.fetch('backend')}"
    puts "fabric\t#{ir.dig('fabric', 'data_width')}bit/id#{ir.dig('fabric', 'local_id_width')}"
    ir.fetch('masters').sort_by { |entry| entry.fetch('index') }.each do |master|
      endpoint = master.fetch('endpoint')
      puts "master[#{master['index']}]\t#{master['name']}:#{endpoint['protocol']}:#{endpoint['data_width']}bit:#{endpoint['clock_domain']}"
    end
    ir.fetch('targets').sort_by { |entry| entry.fetch('index') }.each do |target|
      endpoint = target.fetch('endpoint')
      puts "target[#{target['index']}]\t#{target['name']}:#{endpoint['protocol']}:#{endpoint['data_width']}bit:#{endpoint['clock_domain']}"
    end
    ir.fetch('regions').sort_by { |entry| entry.fetch('start') }.each do |region|
      puts "region\t#{region['name']}:#{hex(region['start'])}-#{hex(region['end'])}:#{region['target']}:#{region['access'].join(',')}"
    end
    ir.fetch('interrupts', []).sort_by { |entry| [entry.fetch('source', 0), entry.fetch('name')] }.each do |irq|
      puts "irq\t#{irq['name']}:source#{irq.fetch('source', 0)}:#{irq.fetch('owner', 'none')}"
    end
    puts "SOCGEN_CONFIG_INSPECT_PASS config=#{ir.fetch('config')} masters=#{ir.fetch('masters').length} " \
         "targets=#{ir.fetch('targets').length} regions=#{ir.fetch('regions').length}"
  end

  def inspect_path(ir, query)
    master_name, target_name, extra = query.split(':', 3)
    error('--path must be MASTER:TARGET', 'SOCGEN-E423') if master_name.to_s.empty? || target_name.to_s.empty? || extra
    master = ir.fetch('masters').find { |entry| entry.fetch('name') == master_name }
    target = ir.fetch('targets').find { |entry| entry.fetch('name') == target_name }
    error("unknown path master #{master_name}", 'SOCGEN-E423') unless master
    error("unknown path target #{target_name}", 'SOCGEN-E423') unless target
    path = ir.fetch('paths').find { |entry| entry.fetch('master') == master_name && entry.fetch('target') == target_name }
    error("path #{query} is not reachable", 'SOCGEN-E425') unless path
    regions = ir.fetch('regions').select do |region|
      region.fetch('target') == target_name && region.fetch('access').include?(master_name)
    end.sort_by { |region| region.fetch('start') }
    budget = SocgenFabricBudget.build(ir).fetch('targets').find { |entry| entry.fetch('name') == target_name }
    puts "field\tvalue"
    puts "path\t#{query}"
    puts "regions\t#{regions.map { |region| "#{region['name']}:#{hex(region['start'])}-#{hex(region['end'])}" }.join(',')}"
    puts "acl\t#{regions.map { |region| region.fetch('access').join(',') }.uniq.join('|')}"
    puts "master_endpoint\t#{master.dig('endpoint', 'protocol')}:#{master.dig('endpoint', 'data_width')}bit:id#{master.dig('endpoint', 'id_width')}"
    puts "target_endpoint\t#{target.dig('endpoint', 'protocol')}:#{target.dig('endpoint', 'data_width')}bit:id#{target.dig('endpoint', 'id_width')}"
    puts "ingress_adapters\t#{master.fetch('adapter_chain').join('|')}"
    puts "target_adapters\t#{target.fetch('adapter_chain').join('|')}"
    puts "cdc\t#{path.fetch('cdc') ? 'yes' : 'no'}:depth=#{budget.dig('cdc', 'command_fifo_depth') || 0}:penalty=#{budget.dig('cdc', 'estimated_penalty_cycles')}"
    puts "outstanding\trequested=#{budget['requested_outstanding']}:limit=#{budget['path_limit']}"
    puts "latency\testimated_min=#{budget['estimated_min_latency_cycles']}:budget=#{budget['latency_budget_cycles'] || 'none'}"
    puts "SOCGEN_CONFIG_INSPECT_PATH_PASS config=#{ir.fetch('config')} path=#{query} regions=#{regions.length}"
  end

  def graph(argv)
    format = 'tsv'
    options, parser = graph_options('socgen.rb graph --project FILE [--lock FILE] [--format tsv|dot]')
    parser.on('--format FORMAT') { |value| format = value }
    parser.parse!(argv)
    finalize_resolution_options(options, argv)
    error('--format must be tsv or dot', 'SOCGEN-E423') unless %w[tsv dot].include?(format)
    ir = resolved_ir(options)
    required = ir.dig('source_contract', 'project_resolution', 'simulation_contract', 'master_expectations') || {}
    target_domains = ir.fetch('targets').to_h { |target| [target.fetch('name'), target.dig('endpoint', 'clock_domain')] }
    master_domains = ir.fetch('masters').to_h { |master| [master.fetch('name'), master.dig('endpoint', 'clock_domain')] }
    master_protocols = ir.fetch('masters').to_h { |master| [master.fetch('name'), master.dig('endpoint', 'protocol')] }
    instance_targets = (ir.dig('source_contract', 'project_resolution', 'instances') || []).to_h do |instance|
      [instance.fetch('name'), instance.fetch('target')]
    end
    irq_by_target = ir.fetch('interrupts', []).group_by do |irq|
      instance_targets[irq.fetch('owner', nil)]
    end.transform_values do |irqs|
      irqs.map { |irq| irq.fetch('source', 0) }.sort
    end
    edges = ir.fetch('regions').flat_map do |region|
      region.fetch('access').map do |master|
        path = ir.fetch('paths').find do |entry|
          entry.fetch('master') == master && entry.fetch('target') == region.fetch('target')
        end
        [master, region.fetch('target'), region.fetch('name'), master_domains.fetch(master),
         target_domains.fetch(region.fetch('target')), path && path.fetch('cdc') ? 'yes' : 'no',
         master_protocols.fetch(master), required.dig(master, 'required') ? 'required' : 'optional',
         irq_by_target.fetch(region.fetch('target'), []).join(',')]
      end
    end.sort
    if format == 'dot'
      puts 'digraph socgen {'
      edges.each do |master, target, region, master_domain, target_domain, cdc, initiator, requirement, irq|
        puts "  \"#{master}\" -> \"#{target}\" [label=\"#{region} #{master_domain}->#{target_domain} cdc=#{cdc} initiator=#{initiator} #{requirement} irq=#{irq}\"];"
      end
      puts '}'
    else
      puts "master\ttarget\tregion\tmaster_domain\ttarget_domain\tcdc\tinitiator\trequirement\tirq_sources"
      edges.each { |edge| puts edge.join("\t") }
    end
    warn "SOCGEN_CONFIG_GRAPH_PASS config=#{ir.fetch('config')} format=#{format} edges=#{edges.length}"
  end

  DIAGNOSTICS = {
    'SOCGEN-E420' => ['address allocation failed', 'check fixed ranges, alignment, pools and allocation lock'],
    'SOCGEN-E421' => ['interrupt allocation failed', 'check source zero, fixed IRQ conflicts and PLIC capacity'],
    'SOCGEN-E422' => ['catalog contract failed', 'fix the catalog schema, provider or referenced capability'],
    'SOCGEN-E423' => ['project input failed', 'fix the project schema, value or CLI argument'],
    'SOCGEN-E424' => ['generated artifact integrity failed', 'regenerate, relock or remove a stale output explicitly'],
    'SOCGEN-E425' => ['composition constraint failed', 'fix island, alias, dependency or connection ownership'],
    'SOCGEN-E426' => ['provider registration failed', 'select a compatible provider and software ABI'],
    'SOCGEN-E427' => ['clock/reset contract failed', 'bind every endpoint to a declared compatible domain'],
    'SOCGEN-E428' => ['software provider contract failed', 'register a matching driver and self-test adapter'],
    'SOCGEN-E431' => ['fabric capacity budget failed', 'increase ID/FIFO capacity or lower outstanding demand'],
    'SOCGEN-E610' => ['simulation contract failed', 'regenerate the schema-2 simulation contract']
  }.freeze

  def explain(argv)
    error('explain requires exactly one SOCGEN-Exxx code', 'SOCGEN-E423') unless argv.length == 1
    code = argv.fetch(0).upcase
    entry = DIAGNOSTICS[code]
    error("unknown diagnostic #{code}", 'SOCGEN-E423') unless entry
    puts "code\tmeaning\taction"
    puts "#{code}\t#{entry[0]}\t#{entry[1]}"
    puts "SOCGEN_CONFIG_EXPLAIN_PASS code=#{code}"
  end

  def installed_catalog
    directory = File.join(ROOT, 'soc', 'catalog')
    paths = Dir.glob(File.join(directory, '**', '*.yaml'))
    return {} if (paths - [File.join(directory, 'core_schema.yaml')]).empty?
    SocgenCatalogLoader.load_directory(directory)
  end

  def doctor(argv)
    error('doctor takes no arguments', 'SOCGEN-E423') unless argv.empty?
    entries = installed_catalog
    tools = { 'ruby' => ['ruby', '--version'], 'verilator' => ['verilator', '--version'],
              'vivado' => ['vivado', '-version'] }
    statuses = tools.to_h do |name, command|
      output, status = Open3.capture2e(*command, chdir: ROOT)
      [name, { 'available' => status.success?, 'version' => output.lines.first.to_s.strip }]
    rescue Errno::ENOENT
      [name, { 'available' => false, 'version' => 'missing' }]
    end
    mem_kib = File.read('/proc/meminfo')[/^MemTotal:\s+(\d+)/, 1].to_i
    disk_output, disk_status = Open3.capture2e('df', '-Pk', ROOT)
    disk_kib = disk_status.success? ? disk_output.lines.last.to_s.split[3].to_i : 0
    puts "check\tstatus\tdetail"
    statuses.each { |name, status| puts "tool.#{name}\t#{status['available'] ? 'PASS' : 'WARN'}\t#{status['version']}" }
    puts "catalog\tPASS\tentries=#{entries.length}"
    cache_root = File.join(ROOT, 'build', 'socgen', 'cache')
    cache_manifests = Dir.glob(File.join(cache_root, '**', 'manifest.json')).sort
    cache_invalid = cache_manifests.count do |path|
      JSON.parse(File.read(path)).fetch('schema') != 2
    rescue JSON::ParserError, KeyError
      true
    end
    cache_locks = Dir.glob(File.join(cache_root, '**', '*.lock')).count
    puts "cache\t#{cache_invalid.zero? ? 'PASS' : 'WARN'}\tentries=#{cache_manifests.length} invalid_manifests=#{cache_invalid} active_locks=#{cache_locks}"
    project_processes = project_process_audit
    puts "processes\t#{project_processes.empty? ? 'PASS' : 'WARN'}\tproject_simulators=#{project_processes.length} pids=#{project_processes.join(',')}"
    puts "memory\tPASS\ttotal_kib=#{mem_kib} soft_percent=60 hard_percent=65"
    puts "disk\t#{disk_kib.positive? ? 'PASS' : 'WARN'}\tavailable_kib=#{disk_kib}"
    puts "SOCGEN_CONFIG_DOCTOR_PASS catalog=#{entries.length} tools=#{statuses.count { |_name, value| value['available'] }} cache=#{cache_manifests.length} processes=#{project_processes.length}"
  end

  def project_process_audit
    whitelist = %w[vivado vivado.bin xsim xsimk xelab xvlog verilator verilator_bin]
    Dir.children('/proc').grep(/\A\d+\z/).filter_map do |pid|
      status = File.read("/proc/#{pid}/status")
      uid = status[/^Uid:\s+(\d+)/, 1].to_i
      next unless uid == Process.uid
      comm = File.read("/proc/#{pid}/comm").strip
      next unless whitelist.include?(comm)
      cwd = File.realpath("/proc/#{pid}/cwd")
      pid if cwd == ROOT || cwd.start_with?("#{ROOT}#{File::SEPARATOR}")
    rescue Errno::ENOENT, Errno::EACCES
      nil
    end.map(&:to_i).sort
  end

  def preset(argv)
    options = { out: nil, replace: false }
    parser = OptionParser.new do |p|
      p.banner = 'socgen.rb preset NAME --out DIR [--replace]'
      p.on('--out DIR') { |value| options[:out] = value }
      p.on('--replace') { options[:replace] = true }
    end
    parser.parse!(argv)
    error('preset requires exactly one NAME', 'SOCGEN-E423') unless argv.length == 1
    error('--out is required', 'SOCGEN-E423') unless options[:out]
    name = argv.fetch(0)
    project_relative = PRESETS[name]
    error("unknown preset #{name}", 'SOCGEN-E423') unless project_relative
    overlay = File.join(ROOT, project_relative)
    out = inside_new_path(options.fetch(:out))
    FileUtils.mkdir_p(File.join(ROOT, 'build', 'socgen'))
    Dir.mktmpdir("preset_#{name}_", File.join(ROOT, 'build', 'socgen')) do |temporary|
      expansion = SocgenPresetOverlay.expand(overlay, root: ROOT)
      project = File.join(temporary, 'project.yaml')
      atomic_yaml(project, expansion.fetch('project'))
      result = SocgenProjectResolver.resolve(project_path: project, root: ROOT)
      lock = File.join(temporary, 'allocation.lock.yaml')
      atomic_yaml(lock, canonical_allocation_lock(result.fetch('allocation_lock'), project))
      arguments = ['--project', project, '--lock', lock, '--out', out]
      arguments << '--replace' if options[:replace]
      generate(arguments)
    end
    verify(out)
    puts "SOCGEN_CONFIG_PRESET_PASS preset=#{name} overlay=#{project_relative} out=#{relative(out)}"
  end

  def init(argv)
    options = { out: nil, name: 'my_soc', profile: 'project_base', core: 'external_axi_master', platform: nil }
    parser = OptionParser.new do |p|
      p.banner = 'socgen.rb init --out FILE [--name NAME] [--platform PROFILE] [--profile BASE] [--core PROVIDER]'
      p.on('--out FILE') { |value| options[:out] = value }
      p.on('--name NAME') { |value| options[:name] = value }
      p.on('--profile NAME') { |value| options[:profile] = value }
      p.on('--core PROVIDER') { |value| options[:core] = value }
      p.on('--platform PROFILE') { |value| options[:platform] = value }
    end
    parser.parse!(argv)
    error('--out is required', 'SOCGEN-E423') unless options[:out]
    error('unexpected arguments', 'SOCGEN-E423') unless argv.empty?
    unless SocgenProjectResolver::SUPPORTED_BASES.key?(options.fetch(:profile))
      error("unsupported project base #{options[:profile]}", 'SOCGEN-E423')
    end
    options[:platform] ||= SocgenPlatformProfileLoader.single_profile(ROOT)
    out = inside_new_path(options.fetch(:out))
    error("project already exists: #{out}", 'SOCGEN-E423') if File.exist?(out)
    template = SocgenProjectTemplate.build(root: ROOT, name: options.fetch(:name),
                                          profile: options.fetch(:profile), provider: options.fetch(:core),
                                          platform: options.fetch(:platform))
    SocgenProjectSchemaValidator.validate(template)
    atomic_yaml(out, template)
    puts "SOCGEN_CONFIG_INIT_PASS project=#{relative(out)} profile=#{options[:profile]}"
  end

  def list_ip(argv)
    error('list-ip takes no arguments', 'SOCGEN-E423') unless argv.empty?
    entries = installed_catalog
    puts "type\tkind\tinstances\tprotocols\tdefault_size\taliases\tinterrupt_role"
    entries.each do |type, entry|
      puts [type, entry.fetch('kind'), "0..#{entry.dig('instances', 'max')}",
            entry.dig('interface', 'protocols').join(','), hex(entry.dig('address', 'default_size')),
            entry.dig('address', 'aliases') ? 'yes' : 'no',
            entry.dig('interrupts', 'role')].join("\t")
    end
    puts "SOCGEN_CONFIG_LIST_IP_PASS entries=#{entries.length}"
  end

  def add_alias(argv)
    options, parser = edit_options(
      'socgen.rb add-alias --project FILE --peripheral NAME --name ALIAS --address MODE [--access M0,M1]'
    )
    parser.on('--peripheral NAME') { |value| options[:peripheral] = value }
    parser.on('--name NAME') { |value| options[:name] = value }
    parser.on('--address MODE') { |value| options[:address] = value }
    parser.on('--access LIST') { |value| options[:access] = value.split(',') }
    parser.parse!(argv)
    error('--peripheral, --name and --address are required', 'SOCGEN-E423') unless
      options[:peripheral] && options[:name] && options[:address]
    error('unexpected arguments', 'SOCGEN-E423') unless argv.empty?
    project_path, project = load_project(options[:project])
    instance = project.fetch('peripherals')[options[:peripheral]]
    error("unknown peripheral #{options[:peripheral]}", 'SOCGEN-E423') unless instance
    entries = SocgenCatalogLoader.load_directory(File.join(ROOT, 'soc', 'catalog'))
    entry = entries.fetch(instance.fetch('type'))
    unless entry.dig('address', 'aliases') && entry.dig('address', 'discrete_windows')
      error("peripheral #{options[:peripheral]} does not support discrete alias windows", 'SOCGEN-E425')
    end
    names = project.fetch('peripherals').keys + project.fetch('peripherals').values.flat_map do |item|
      item.fetch('aliases', []).map { |alias_entry| alias_entry.fetch('name') }
    end
    error("configuration name #{options[:name]} already exists", 'SOCGEN-E425') if names.include?(options[:name])
    alias_entry = {
      'name' => options[:name], 'address' => options[:address],
      'access' => options.fetch(:access, instance.fetch('access')).dup
    }
    instance['aliases'] = [*instance.fetch('aliases', []), alias_entry]
    write_valid_project(project_path, project)
    puts "SOCGEN_CONFIG_ADD_ALIAS_PASS project=#{relative(project_path)} " \
         "peripheral=#{options[:peripheral]} name=#{options[:name]}"
  rescue KeyError => exception
    error("alias input is missing #{exception.key}", 'SOCGEN-E423')
  end

  def remove_alias(argv)
    options, parser = edit_options('socgen.rb remove-alias --project FILE --peripheral NAME --name ALIAS')
    parser.on('--peripheral NAME') { |value| options[:peripheral] = value }
    parser.on('--name NAME') { |value| options[:name] = value }
    parser.parse!(argv)
    error('--peripheral and --name are required', 'SOCGEN-E423') unless options[:peripheral] && options[:name]
    error('unexpected arguments', 'SOCGEN-E423') unless argv.empty?
    project_path, project = load_project(options[:project])
    instance = project.fetch('peripherals')[options[:peripheral]]
    error("unknown peripheral #{options[:peripheral]}", 'SOCGEN-E423') unless instance
    aliases = instance.fetch('aliases', [])
    retained = aliases.reject { |entry| entry.fetch('name') == options[:name] }
    error("unknown alias #{options[:name]} for #{options[:peripheral]}", 'SOCGEN-E425') if retained.length == aliases.length
    retained.empty? ? instance.delete('aliases') : instance['aliases'] = retained
    write_valid_project(project_path, project)
    puts "SOCGEN_CONFIG_REMOVE_ALIAS_PASS project=#{relative(project_path)} " \
         "peripheral=#{options[:peripheral]} name=#{options[:name]}"
  end

  def add(argv)
    options, parser = edit_options('socgen.rb add --project FILE --type TYPE --name NAME')
    parser.on('--type TYPE') { |value| options[:type] = value }
    parser.on('--name NAME') { |value| options[:name] = value }
    parser.parse!(argv)
    error('--type and --name are required', 'SOCGEN-E423') unless options[:type] && options[:name]
    project_path, project = load_project(options[:project])
    entries = SocgenCatalogLoader.load_directory(File.join(ROOT, 'soc', 'catalog'))
    entry = entries[options[:type]]
    error("unknown Catalog type #{options[:type]}", 'SOCGEN-E422') unless entry
    error("peripheral #{options[:name]} already exists", 'SOCGEN-E423') if
      project.fetch('peripherals').key?(options[:name])
    protocol = entry.dig('interface', 'default_protocol')
    instance = {
      'type' => options[:type], 'enabled' => true, 'address' => 'locked_auto',
      'irq' => entry.dig('interrupts', 'role') == 'plic_source' ? 'auto' : 'none',
      'access' => ['core'], 'size' => entry.dig('address', 'default_size'),
      'protocol' => protocol
    }
    if %w[apb3 apb4].include?(protocol)
      island = project.fetch('islands', {}).find { |_name, item| item['protocol'].to_s == protocol }
      error("project has no #{protocol} island for #{options[:name]}", 'SOCGEN-E425') unless island
      instance['island'] = island.first
    else
      instance['clock_domain'] = entry.dig('clocking', 'allowed_domains').first
    end
    project.fetch('peripherals')[options[:name]] = instance
    write_valid_project(project_path, project)
    puts "SOCGEN_CONFIG_ADD_PASS project=#{relative(project_path)} name=#{options[:name]} type=#{options[:type]}"
  end

  def set_enabled(argv, enabled)
    options, parser = edit_options("socgen.rb #{enabled ? 'enable' : 'disable'} --project FILE NAME")
    parser.parse!(argv)
    error('exactly one peripheral name is required', 'SOCGEN-E423') unless argv.length == 1
    project_path, project = load_project(options[:project])
    name = argv.first
    instance = project.fetch('peripherals')[name]
    error("unknown peripheral #{name}", 'SOCGEN-E423') unless instance
    if !enabled && project.dig('system', 'provider_backend') == 'instance_adapters' &&
       %w[clint plic uart].include?(instance.fetch('type'))
      error("simple SoC cannot disable mandatory #{instance.fetch('type')} instance #{name}", 'SOCGEN-E422')
    end
    instance['enabled'] = enabled
    write_valid_project(project_path, project)
    puts "SOCGEN_CONFIG_#{enabled ? 'ENABLE' : 'DISABLE'}_PASS project=#{relative(project_path)} name=#{name}"
  end

  def set_value(argv)
    options, parser = edit_options('socgen.rb set --project FILE PATH=VALUE')
    parser.parse!(argv)
    error('exactly one PATH=VALUE assignment is required', 'SOCGEN-E423') unless argv.length == 1
    path_text, encoded = argv.first.split('=', 2)
    error('assignment must be PATH=VALUE', 'SOCGEN-E423') unless encoded
    path = path_text.split('.')
    allowed = (path.length == 2 && path.first == 'system') ||
              (path.length == 3 && %w[peripherals islands address_pools].include?(path.first))
    error("unsupported editable path #{path_text}", 'SOCGEN-E423') unless allowed
    project_path, project = load_project(options[:project])
    parent = path[0..-2].reduce(project) do |cursor, key|
      error("unknown configuration object #{key} in #{path_text}", 'SOCGEN-E423') unless cursor[key].is_a?(Hash)
      cursor[key]
    end
    parent[path.last] = parse_value(encoded)
    write_valid_project(project_path, project)
    puts "SOCGEN_CONFIG_SET_PASS project=#{relative(project_path)} path=#{path_text}"
  end

  def validate(argv)
    options = resolution_options(argv, 'socgen.rb validate --project FILE [--lock FILE]')
    result = resolve_project(options)
    config = result.fetch('config')
    puts "SOCGEN_CONFIG_VALIDATE_PASS project=#{relative(options[:project])} " \
         "name=#{config.fetch('name')} targets=#{config.fetch('targets').length} " \
         "regions=#{config.fetch('regions').length} allocation=#{result.dig('diff', 'status')}"
  end

  def resolve(argv)
    options = resolution_options(argv, 'socgen.rb resolve --project FILE --out DIR [--lock FILE]', out: true)
    result = resolve_project(options)
    out = inside_new_path(options.fetch(:out))
    FileUtils.mkdir_p(out)
    atomic_yaml(File.join(out, 'resolved_config.yaml'), result.fetch('config'))
    atomic_yaml(File.join(out, 'allocation_lock.candidate.yaml'), result.fetch('allocation_lock'))
    atomic_yaml(File.join(out, 'allocation_diff.yaml'), result.fetch('diff'))
    puts "SOCGEN_CONFIG_RESOLVE_PASS project=#{relative(options[:project])} out=#{relative(out)} " \
         "allocation=#{result.dig('diff', 'status')}"
  end

  def diff(argv)
    options = resolution_options(argv, 'socgen.rb diff --project FILE [--lock FILE]')
    result = resolve_project(options)
    puts YAML.dump(result.fetch('diff')).sub(/\A---\s*\n/, '')
    puts "SOCGEN_CONFIG_DIFF_PASS project=#{relative(options[:project])} status=#{result.dig('diff', 'status')}"
  end

  def lock(argv)
    options = resolution_options(argv, 'socgen.rb lock --project FILE [--lock FILE]')
    lock_path = options.fetch(:lock)
    error('project and allocation lock must be separate', 'SOCGEN-E424') if lock_path == options.fetch(:project)
    FileUtils.mkdir_p(File.dirname(lock_path))
    result = with_publish_lock(lock_path) do
      resolved = resolve_project(options)
      atomic_yaml(lock_path, resolved.fetch('allocation_lock'))
      resolved
    end
    puts "SOCGEN_CONFIG_LOCK_PASS project=#{relative(options[:project])} lock=#{relative(lock_path)} " \
         "previous=#{result.dig('diff', 'status')}"
  end

  def verify_command(argv)
    options = { out: nil }
    parser = OptionParser.new do |p|
      p.banner = 'socgen.rb verify --out DIR'
      p.on('--out DIR') { |value| options[:out] = value }
    end
    parser.parse!(argv)
    error('--out is required', 'SOCGEN-E424') unless options[:out]
    error('unexpected arguments', 'SOCGEN-E424') unless argv.empty?
    verify(inside_existing_path(options[:out]))
  end

  def simulation_action(argv, action)
    options = { out: nil, simulator: nil, work: nil, seed: nil }
    parser = OptionParser.new do |p|
      p.banner = "socgen.rb #{action} --out DIR [--simulator verilator|xsim] [--work DIR] [--seed N]"
      p.on('--out DIR') { |value| options[:out] = value }
      p.on('--simulator NAME') { |value| options[:simulator] = value }
      p.on('--work DIR') { |value| options[:work] = value }
      p.on('--seed N', Integer) { |value| options[:seed] = value }
    end
    parser.parse!(argv)
    error('--out is required', 'SOCGEN-E610') unless options[:out]
    error('unexpected arguments', 'SOCGEN-E610') unless argv.empty?
    out = inside_existing_path(options.fetch(:out))
    # The shared runner verifies the complete archive before using any build.
    contract_path = File.join(out, 'generated', 'simulation_contract.yaml')
    error('generated output lacks simulation_contract.yaml', 'SOCGEN-E610') unless File.file?(contract_path)
    contract = load_yaml(contract_path)
    simulator = options[:simulator] || contract.dig('run', 'default_simulator')
    error('simulator must be verilator or xsim', 'SOCGEN-E610') unless %w[verilator xsim].include?(simulator)
    seed = options[:seed] || contract.dig('run', 'seed')
    error('seed must fit 32 bits', 'SOCGEN-E610') unless seed.is_a?(Integer) && seed.between?(0, 0xffff_ffff)
    key = sha256(File.join(out, 'lock.yaml'))[0, 16]
    work = options[:work] || File.join(ROOT, 'build', 'socgen', 'runs', contract.fetch('config'), key, simulator)
    work = safe_simulation_work_path(work, generated: out)
    runner_action = action
    runner_action = 'all' if action == 'run' && !File.file?(File.join(work, 'BUILD_PASS'))
    run_inner(['bash', SIM_RUNNER, out, work, simulator, runner_action, seed.to_s])
    marker = action == 'build' ? 'BUILD' : 'RUN'
    puts "SOCGEN_CONFIG_#{marker}_PASS project=#{contract.fetch('config')} simulator=#{simulator} " \
         "work=#{relative(work)} seed=#{seed}"
  end

  def resolve_project(options)
    SocgenProjectResolver.resolve(
      project_path: options.fetch(:project), root: ROOT,
      previous_lock_path: File.file?(options.fetch(:lock)) ? options.fetch(:lock) : nil
    )
  end

  def resolved_ir(options)
    result = resolve_project(options)
    scratch_root = File.join(ROOT, 'build', 'socgen')
    FileUtils.mkdir_p(scratch_root)
    Dir.mktmpdir('diagnostic_', scratch_root) do |temporary|
      config = File.join(temporary, 'resolved_config.yaml')
      output = File.join(temporary, 'generated')
      atomic_yaml(config, result.fetch('config'))
      log, status = Open3.capture2e(
        'ruby', SOCGEN, '--project', options.fetch(:project),
        *(File.file?(options.fetch(:lock)) ? ['--allocation-lock', options.fetch(:lock)] : []),
        '--out', output, chdir: ROOT
      )
      error("diagnostic IR generation failed: #{log.lines.last.to_s.strip}", 'SOCGEN-E424') unless status.success?
      return load_yaml(File.join(output, 'resolved_ir.yaml'))
    end
  end

  def graph_options(banner)
    options = { project: DEFAULT_PROJECT, lock: nil }
    parser = OptionParser.new do |p|
      p.banner = banner
      p.on('--project FILE') { |value| options[:project] = value }
      p.on('--lock FILE') { |value| options[:lock] = value }
    end
    [options, parser]
  end

  def finalize_resolution_options(options, argv)
    error('unexpected arguments', 'SOCGEN-E423') unless argv.empty?
    options[:project] = inside_existing_path(options.fetch(:project))
    options[:lock] = options[:lock] ? inside_new_path(options[:lock]) : default_lock(options.fetch(:project))
  end

  def resolution_options(argv, banner, out: false, replace: false)
    options = { project: DEFAULT_PROJECT, lock: nil, out: nil, replace: false }
    parser = OptionParser.new do |p|
      p.banner = banner
      p.on('--project FILE') { |value| options[:project] = value }
      p.on('--lock FILE') { |value| options[:lock] = value }
      p.on('--out DIR') { |value| options[:out] = value } if out
      p.on('--replace') { options[:replace] = true } if replace
      p.on('--update-lock') { options[:update_lock] = true } if replace
    end
    parser.parse!(argv)
    error('unexpected arguments', 'SOCGEN-E423') unless argv.empty?
    options[:project] = inside_existing_path(options.fetch(:project))
    options[:lock] = options[:lock] ? inside_new_path(options[:lock]) : default_lock(options.fetch(:project))
    error('--out is required', 'SOCGEN-E423') if out && !options[:out]
    options
  end

  def edit_options(banner)
    options = { project: DEFAULT_PROJECT }
    parser = OptionParser.new do |p|
      p.banner = banner
      p.on('--project FILE') { |value| options[:project] = value }
    end
    [options, parser]
  end

  def load_project(path)
    real = inside_existing_path(path)
    value = load_yaml(real)
    SocgenProjectSchemaValidator.validate(value)
    [real, value]
  end

  def write_valid_project(path, project)
    SocgenProjectSchemaValidator.validate(project)
    atomic_yaml(path, project)
  end

  def parse_value(text)
    value = YAML.safe_load(text, permitted_classes: [], aliases: false)
    error('set value must be a scalar or scalar array', 'SOCGEN-E423') unless
      value.is_a?(String) || value.is_a?(Integer) || value == true || value == false ||
      (value.is_a?(Array) && value.all? { |entry| entry.is_a?(String) || entry.is_a?(Integer) })
    value
  rescue Psych::Exception => exception
    error("invalid set value: #{exception.message.lines.first.strip}", 'SOCGEN-E423')
  end

  def load_yaml(path)
    YAML.safe_load(File.read(path), permitted_classes: [], aliases: false)
  rescue Psych::Exception => exception
    error("invalid YAML in #{path}: #{exception.message.lines.first.strip}", 'SOCGEN-E423')
  end

  def atomic_yaml(path, value)
    FileUtils.mkdir_p(File.dirname(path))
    temporary = "#{path}.tmp.#{$$}"
    File.write(temporary, YAML.dump(value).sub(/\A---\s*\n/, ''))
    File.rename(temporary, path)
  ensure
    FileUtils.rm_f(temporary) if defined?(temporary)
  end

  def run_inner(command)
    output, status = Open3.capture2e(*command, chdir: ROOT)
    $stdout.write(output)
    error("command failed: #{command.join(' ')}", 'SOCGEN-E424') unless status.success?
  end

  def default_lock(project)
    project.sub(/\.ya?ml\z/, '') + '.lock.yaml'
  end

  def inside_existing_path(path)
    error('supply --project FILE or set SOCGEN_PROJECT in a populated workspace', 'SOCGEN-E423') if path.nil?
    expanded = File.expand_path(path, Dir.pwd)
    error("path does not exist: #{expanded}", 'SOCGEN-E423') unless File.exist?(expanded)
    inside_path(expanded)
  end

  def inside_new_path(path)
    inside_path(File.expand_path(path, Dir.pwd))
  end

  def safe_simulation_work_path(path, generated:)
    expanded = inside_new_path(path)
    build_root = File.realpath(File.join(ROOT, 'build'))
    parent = File.exist?(expanded) ? File.realpath(expanded) : File.realpath(existing_parent(expanded))
    unless parent == build_root || parent.start_with?("#{build_root}#{File::SEPARATOR}")
      error("simulation work directory must be below #{build_root}: #{expanded}", 'SOCGEN-E610')
    end
    generated = File.realpath(generated)
    work = File.exist?(expanded) ? File.realpath(expanded) : expanded
    overlaps = work == generated || work.start_with?("#{generated}#{File::SEPARATOR}") ||
      generated.start_with?("#{work}#{File::SEPARATOR}")
    error("simulation work directory overlaps generated output: #{expanded}", 'SOCGEN-E610') if overlaps
    expanded
  end

  def inside_path(path)
    root = File.realpath(ROOT)
    parent = File.exist?(path) ? File.realpath(path) : File.realpath(existing_parent(path))
    error("path escapes repository: #{path}", 'SOCGEN-E423') unless
      parent == root || parent.start_with?("#{root}#{File::SEPARATOR}")
    path
  end

  def existing_parent(path)
    cursor = File.dirname(path)
    cursor = File.dirname(cursor) until File.exist?(cursor)
    cursor
  end

  def relative(path)
    Pathname.new(path).relative_path_from(Pathname.new(ROOT)).to_s
  end

  def sha256(path)
    Digest::SHA256.file(path).hexdigest
  end

  def hex(value)
    format('0x%x', value)
  end

  def usage
    puts <<~TEXT
      usage: socgen.rb COMMAND [options]
      commands: init configure list-ip add add-alias remove-alias enable disable set validate resolve diff lock generate verify build run preset inspect graph explain doctor
      lower-level compiler: socgen.rb --config FILE --out DIR [options]
    TEXT
    exit 0
  end

  def error(message, code)
    raise SocgenDiagnostics::Error.new(message, code: code, context: 'socgen.rb CLI')
  end
end

begin
  SocgenConfigCLI.run(ARGV)
rescue SocgenDiagnostics::Error, OptionParser::ParseError, KeyError, Errno::ENOENT => error
  formatted = error.respond_to?(:formatted) ? error.formatted : error.message
  warn "SOCGEN_CONFIG_ERROR #{formatted}"
  exit 2
end
