# frozen_string_literal: true

require 'json'
require_relative '../providers/targets/registry'
require_relative '../providers/masters/default_registry'
require_relative '../contracts/connection_graph'
require_relative 'endpoint_renderer'
require_relative 'interrupt_router_emitter'
require_relative 'sideband_link_emitter'

# Compose system roles using the installed providers. Bus
# planning remains in the typed fabric; this composer only joins resolved
# endpoints and immutable per-instance adapter fragments.
module SocgenProjectTopEmitter
  class Error < StandardError; end

  module_function

  def emit(ir)
    resolution = ir.dig('source_contract', 'project_resolution') || {}
    return { files: {}, design_names: [] } unless resolution['provider_backend'] == 'instance_adapters'
    instances = resolution.fetch('instances').sort_by { |entry| entry.fetch('name') }
    registry_file = File.expand_path('../providers/targets/default_registry.rb', __dir__)
    fail_emit('project requires an external target adapter registry') unless File.file?(registry_file)
    require registry_file
    registry = SocgenProviders::DefaultRegistry.build
    fragments = instances.map do |instance|
      registry.emit(instance.fetch('binding'), instance, context(ir, resolution))
    rescue SocgenDiagnostics::Error => error
      fail_emit(error.message)
    end
    master_instance = resolution['master_instance']
    master_fragment = nil
    if master_instance
      implementation = selected_core_implementation(ir)
      master_fragment = SocgenMasterProviders::DefaultRegistry.build.emit(
        master_instance.fetch('binding'), master_instance,
        master_context(ir, implementation, resolution)
      )
    end
    graph = SocgenConnectionGraph.build(
      ir: ir, instances: instances, fragments: fragments, master_fragment: master_fragment,
      sideband_links: resolution.fetch('sideband_links', [])
    )
    validate_composition!(ir, fragments)
    extended = fragments.any? do |fragment|
      !fragment.initiator_endpoints.empty? || !fragment.sideband_endpoints.empty?
    end
    config = ir.fetch('config')
    top_name = "#{config}_design_top.sv"
    provider_module = master_fragment ? "socgen_#{config}_provider_top" : "socgen_#{config}_design_top"
    provider_emission = emit_top(
      ir, instances, fragments, extended, resolution, module_name: provider_module
    )
    contents = provider_emission.fetch(:rtl)
    if master_fragment
      contents = "#{contents}\n#{emit_master_top(
        ir, instances, fragments, master_fragment,
        module_name: "socgen_#{config}_design_top", provider_module: provider_module,
        extended: extended
      )}"
    end
    fragment_contracts = {
      'schema' => 1, 'graph' => graph,
      'providers' => fragments.to_h { |fragment| [fragment.to_h.fetch('instance_name'), fragment.to_h] },
      'master' => master_fragment&.to_h
    }
    contract_name = "#{ir.fetch('config')}_provider_fragments.json"
    connection_name = "#{ir.fetch('config')}_connection_report.json"
    { files: {
        top_name => contents,
        contract_name => JSON.pretty_generate(fragment_contracts) + "\n",
        connection_name => JSON.pretty_generate(graph) + "\n"
      },
      design_names: [top_name], top_name: top_name,
      artifact_names: [contract_name, connection_name], fragment_contracts: fragment_contracts }
  rescue KeyError => error
    fail_emit("project composition is missing #{error.key}")
  rescue SocgenConnectionGraph::Error => error
    fail_emit("project connection graph is invalid: #{error.message}")
  rescue SocgenEndpointRenderer::Error => error
    fail_emit("project endpoint rendering failed: #{error.message}")
  end

  def validate_composition!(ir, fragments)
    cpu_interrupt_contract(fragments)
    core = ir.fetch('masters').find { |entry| entry['name'] == 'core' }
    fail_emit('simple SoC requires an AXI4 core master') unless core&.dig('endpoint', 'protocol') == 'axi4'
    expected_internal = fragments.flat_map(&:initiator_endpoints).map { |entry| entry.fetch('name') }
    fail_emit('provider fragments contain duplicate initiator endpoints') unless
      expected_internal.uniq.length == expected_internal.length
    actual_internal = ir.fetch('masters').reject { |entry| entry['name'] == 'core' }.map { |entry| entry['name'] }
    fail_emit('provider initiator master set does not match resolved instances') unless
      actual_internal.sort == expected_internal.sort
  end

  def emit_top(ir, instances, fragments, extended, resolution, module_name:)
    config = ir.fetch('config')
    targets = ir.fetch('targets')
    islands = ir.fetch('islands').to_h { |entry| [entry.fetch('target'), entry] }
    cpu_interrupts = cpu_interrupt_contract(fragments)
    plic = instance_for_interrupt(instances, fragments, cpu_interrupts.fetch('external'))
    external_targets = external_targets(targets, instances, fragments)
    ports = clock_reset_ports(resolution, extended) + [
      '  AXI_BUS.Slave master_core',
      "  output logic [#{cpu_interrupts.fetch('timer').fetch('width') - 1}:0] timer_irq_o",
      "  output logic [#{cpu_interrupts.fetch('software').fetch('width') - 1}:0] software_irq_o",
      "  output logic [#{cpu_interrupts.fetch('external').fetch('width') - 1}:0] external_irq_o",
      *external_port_declarations(fragments),
      *telemetry_port_declarations(ir)
    ]
    external_targets.each { |target| ports << "  AXI_BUS.Master target_#{target.fetch('name')}" }

    address_width = ir.dig('fabric', 'address_width')
    declarations = target_declarations(targets, islands, external_targets, address_width)
    ir.fetch('masters').reject { |master| master['name'] == 'core' }.each do |master|
      declarations << SocgenEndpointRenderer.declaration(
        signal: "master_#{master.fetch('name')}", endpoint: master.fetch('endpoint'),
        address_width: address_width
      )
    end
    declarations.concat(fragments.flat_map(&:declarations))
    irq = SocgenInterruptRouterEmitter.emit(
      instances: instances, fragments: fragments, plic: plic,
      clock_resolver: ->(domain) { clock_signal(domain, resolution) },
      reset_resolver: ->(domain) { reset_signal(domain, resolution) }
    )
    declarations.concat(irq.fetch(:declarations))
    connections = config_connections(resolution)
    ir.fetch('masters').each do |master|
      name = master.fetch('name')
      domain = master.dig('endpoint', 'clock_domain')
      connections << ".master_#{name}_clk_i(#{clock_signal(domain, resolution)})"
      connections << ".master_#{name}_rst_ni(#{reset_signal(domain, resolution)})"
      connections << ".master_#{name}(master_#{name})"
    end
    targets.each do |target|
      name = target.fetch('name')
      domain = target.dig('endpoint', 'clock_domain')
      signal = external_targets.any? { |entry| entry.fetch('name') == name } ? "target_#{name}" : "provider_#{name}"
      connections << ".target_#{name}_clk_i(#{clock_signal(domain, resolution)})"
      connections << ".target_#{name}_rst_ni(#{reset_signal(domain, resolution)})"
      connections << ".target_#{name}(#{signal})"
    end
    bus_clock_assignments = bus_clock_assignments(ir, instances, resolution)
    sideband = SocgenSidebandLinkEmitter.emit(
      links: resolution.fetch('sideband_links', []), fragments: fragments,
      clock_resolver: ->(domain) { clock_signal(domain, resolution) },
      reset_resolver: ->(domain) { reset_signal(domain, resolution) }
    )
    declarations.concat(sideband.fetch(:declarations))
    rtl = <<~SV
      // Generated instance-adapter project composition. Do not edit.
      module #{module_name} (
      #{ports.join(",\n")}
      );
      #{clock_reset_normalization(resolution)}
      #{declarations.uniq.join("\n")}
      #{bus_clock_assignments}
      socgen_#{config}_typed_fabric_top i_fabric (
          #{connections.join(",\n    ")}
        );
      #{fragments.flat_map(&:instances).join("\n")}
      #{sideband.fetch(:instances).join("\n")}
      #{irq.fetch(:logic)}
      endmodule
    SV
    { rtl: rtl, ports: ports }
  end

  def target_declarations(targets, islands, external_targets, address_width)
    targets.filter_map do |target|
      name = target.fetch('name')
      next if external_targets.any? { |entry| entry.fetch('name') == name }
      endpoint = target.fetch('endpoint')
      count = islands.fetch(name).fetch('peripherals').length if islands.key?(name)
      SocgenEndpointRenderer.declaration(
        signal: "provider_#{name}", endpoint: endpoint,
        address_width: address_width, array_size: count
      )
    end
  end

  def selected_core_implementation(ir)
    implementations = ir.dig('source_contract', 'master_implementations') || []
    implementations.find { |entry| entry['master'] == 'core' }
  end

  def master_context(ir, implementation, resolution)
    core = ir.fetch('masters').find { |entry| entry['name'] == 'core' }.fetch('endpoint')
    core_domain = core.fetch('clock_domain', 'fabric')
    {
      endpoint: core, address_width: ir.dig('fabric', 'address_width'),
      implementation: implementation,
      clock_signal: ->(domain) { clock_signal(domain, resolution) },
      reset_signal: lambda do |domain|
        domain == core_domain ? 'socgen_cpu_release_rst_ni' : reset_signal(domain, resolution)
      end,
      interrupt_signal: ->(role) { "socgen_cpu_#{role}_irq" }
    }
  end

  def emit_master_top(ir, instances, provider_fragments, fragment, module_name:, provider_module:, extended:)
    config = ir.fetch('config')
    resolution = ir.dig('source_contract', 'project_resolution') || {}
    cpu_interrupts = cpu_interrupt_contract(provider_fragments)
    targets = ir.fetch('targets')
    external_targets = external_targets(targets, instances, provider_fragments)
    ports = clock_reset_ports(resolution, extended) + [
      "  output logic [#{cpu_interrupts.fetch('timer').fetch('width') - 1}:0] timer_irq_o",
      "  output logic [#{cpu_interrupts.fetch('software').fetch('width') - 1}:0] software_irq_o",
      "  output logic [#{cpu_interrupts.fetch('external').fetch('width') - 1}:0] external_irq_o",
      *external_port_declarations(provider_fragments),
      *telemetry_port_declarations(ir)
    ]
    ports.concat(external_port_declarations([fragment]))
    ports.concat(fragment.ports)
    external_targets.each { |target| ports << "  AXI_BUS.Master target_#{target.fetch('name')}" }
    core_domain = core_clock_domain(ir)
    interrupt_cdc = core_interrupt_logic(
      cpu_interrupts, instances, provider_fragments, resolution, core_domain
    )
    target_connections = external_targets.map do |target|
      ".target_#{target.fetch('name')}(target_#{target.fetch('name')})"
    end
    provider_connections = clock_reset_child_connections(resolution) + external_port_connections(provider_fragments) + [
      ".master_core(#{fragment.master_signal})",
      '.timer_irq_o(timer_irq_o)', '.software_irq_o(software_irq_o)',
      '.external_irq_o(external_irq_o)',
      '.fabric_idle_o(fabric_idle_o)', '.decerr_count_o(decerr_count_o)',
      '.master_accepted_count_o(master_accepted_count_o)',
      '.master_completed_count_o(master_completed_count_o)',
      '.master_outstanding_o(master_outstanding_o)',
      '.master_outstanding_hwm_o(master_outstanding_hwm_o)',
      '.master_command_stall_cycles_o(master_command_stall_cycles_o)',
      '.master_response_stall_cycles_o(master_response_stall_cycles_o)',
      '.master_overflow_status_o(master_overflow_status_o)',
      '.master_command_wait_max_o(master_command_wait_max_o)',
      '.master_max_service_gap_o(master_max_service_gap_o)',
      '.master_response_error_count_o(master_response_error_count_o)',
      '.master_cdc_high_water_o(master_cdc_high_water_o)',
      '.target_cdc_high_water_o(target_cdc_high_water_o)',
      '.target_queue_high_water_o(target_queue_high_water_o)',
      *target_connections
    ]
    rtl = <<~SV
      // Generated composition for the selected master provider adapter.
      module #{module_name} (
      #{ports.join(",\n")}
      );
      #{clock_reset_normalization(resolution, core_domain: core_domain)}
      #{fragment.declarations.join("\n")}
      #{interrupt_cdc.fetch(:declarations)}
      #{fragment.instances.join("\n")}

      #{interrupt_cdc.fetch(:logic)}

        #{provider_module} i_provider (
          #{provider_connections.join(",\n      ")}
        );
      endmodule
    SV
    rtl
  end

  def bus_clock_assignments(ir, instances, resolution)
    lines = []
    ir.fetch('masters').reject { |master| master['name'] == 'core' }.each do |master|
      domain = master.dig('endpoint', 'clock_domain')
      lines.concat(SocgenEndpointRenderer.clock_assignments(
        signal: "master_#{master['name']}", endpoint: master.fetch('endpoint'),
        clock: clock_signal(domain, resolution), reset: reset_signal(domain, resolution)
      ))
    end
    instances.each do |entry|
      target = ir.fetch('targets').find { |candidate| candidate['name'] == entry['target'] }
      next unless target
      lines.concat(SocgenEndpointRenderer.clock_assignments(
        signal: "provider_#{entry['target']}", endpoint: target.fetch('endpoint'),
        clock: clock_signal(entry['clock_domain'], resolution),
        reset: reset_signal(entry['clock_domain'], resolution)
      ))
    end
    lines.join("\n")
  end

  def external_port_declarations(fragments)
    ports = {}
    fragments.flat_map(&:external_ports).reject { |port| port['kind'] == 'bus' }.each do |port|
      name = port.fetch('name')
      contract = port.slice('direction', 'width', 'packed')
      if ports.key?(name) && ports.fetch(name) != contract
        fail_emit("external port #{name} has conflicting direction or width")
      end
      ports[name] = contract
    end
    ports.map do |name, contract|
      width = contract.fetch('width')
      range = width == 1 && !contract['packed'] ? '' : " [#{width - 1}:0]"
      net = contract.fetch('direction') == 'inout' ? 'wire' : 'logic'
      "  #{contract.fetch('direction')} #{net}#{range} #{name}"
    end
  end

  def external_port_connections(fragments)
    fragments.flat_map(&:external_ports).reject { |port| port['kind'] == 'bus' }
             .map { |port| port.fetch('name') }.uniq.map do |name|
      ".#{name}(#{name})"
    end
  end

  def context(ir, resolution)
    {
      target_endpoint: ->(name) { ir.fetch('targets').find { |entry| entry['name'] == name }.fetch('endpoint') },
      clock_signal: ->(domain) { clock_signal(domain, resolution) },
      reset_signal: ->(domain) { reset_signal(domain, resolution) }
    }
  end

  def config_connections(resolution)
    [
      ".fabric_clk_i(#{clock_signal('fabric', resolution)})",
      ".fabric_rst_ni(#{reset_signal('fabric', resolution)})",
      ".cfg_awaddr_i('0)", ".cfg_awvalid_i(1'b0)", '.cfg_awready_o()',
      ".cfg_wdata_i('0)", ".cfg_wstrb_i('0)", ".cfg_wvalid_i(1'b0)", '.cfg_wready_o()',
      '.cfg_bresp_o()', '.cfg_bvalid_o()', ".cfg_bready_i(1'b0)",
      ".cfg_araddr_i('0)", ".cfg_arvalid_i(1'b0)", '.cfg_arready_o()',
      '.cfg_rdata_o()', '.cfg_rresp_o()', '.cfg_rvalid_o()', ".cfg_rready_i(1'b0)",
      '.fabric_enable_o()', '.quiesce_o()', '.cfg_apply_pulse_o()', '.fabric_idle_o(fabric_idle_o)',
      '.master_cfg_o()', '.decerr_count_o(decerr_count_o)',
      '.master_accepted_count_o(master_accepted_count_o)',
      '.master_completed_count_o(master_completed_count_o)',
      '.master_outstanding_o(master_outstanding_o)',
      '.master_outstanding_hwm_o(master_outstanding_hwm_o)',
      '.master_command_stall_cycles_o(master_command_stall_cycles_o)',
      '.master_response_stall_cycles_o(master_response_stall_cycles_o)',
      '.master_overflow_status_o(master_overflow_status_o)',
      '.master_command_wait_max_o(master_command_wait_max_o)',
      '.master_max_service_gap_o(master_max_service_gap_o)',
      '.master_response_error_count_o(master_response_error_count_o)',
      '.master_cdc_high_water_o(master_cdc_high_water_o)',
      '.target_cdc_high_water_o(target_cdc_high_water_o)',
      '.target_queue_high_water_o(target_queue_high_water_o)'
    ]
  end

  def telemetry_port_declarations(ir)
    masters = ir.fetch('masters').length
    targets = ir.fetch('targets').length
    [
      '  output logic fabric_idle_o',
      "  output logic [#{masters - 1}:0][31:0] decerr_count_o",
      "  output logic [#{masters - 1}:0][31:0] master_accepted_count_o",
      "  output logic [#{masters - 1}:0][31:0] master_completed_count_o",
      "  output logic [#{masters - 1}:0][31:0] master_outstanding_o",
      "  output logic [#{masters - 1}:0][31:0] master_outstanding_hwm_o",
      "  output logic [#{masters - 1}:0][31:0] master_command_stall_cycles_o",
      "  output logic [#{masters - 1}:0][31:0] master_response_stall_cycles_o",
      "  output logic [#{masters - 1}:0] master_overflow_status_o",
      "  output logic [#{masters - 1}:0][31:0] master_command_wait_max_o",
      "  output logic [#{masters - 1}:0][31:0] master_max_service_gap_o",
      "  output logic [#{masters - 1}:0][31:0] master_response_error_count_o",
      "  output logic [#{masters - 1}:0][31:0] master_cdc_high_water_o",
      "  output logic [#{targets - 1}:0][31:0] target_cdc_high_water_o",
      "  output logic [#{targets - 1}:0][31:0] target_queue_high_water_o"
    ]
  end

  def clock_signal(domain, resolution = {})
    declared = resolution.fetch('clock_domains', {})[domain]
    return declared.fetch('clock_port') if declared
    SocgenInterruptRouterEmitter.clock_signal(domain)
  end

  def reset_signal(domain, resolution = {})
    declared = resolution.fetch('clock_domains', {})[domain]
    return "socgen_#{domain}_rst_ni" if declared
    SocgenInterruptRouterEmitter.reset_signal(domain)
  end

  def clock_reset_normalization(resolution, core_domain: nil)
    domains = resolution.fetch('clock_domains', {})
    return '' if domains.empty?

    lines = []
    ordered_clock_domains(domains).each do |domain, contract|
      raw_reset = contract.fetch('reset_active', 'low') == 'low' ?
        contract.fetch('reset_port') : "~#{contract.fetch('reset_port')}"
      lines << "  logic socgen_#{domain}_rst_ni;"
      lines << <<~SV.chomp
        ocn_reset_sync i_socgen_#{domain}_reset_sync (
          .clk_i(#{contract.fetch('clock_port')}), .arst_ni(#{raw_reset}),
          .rst_ni(socgen_#{domain}_rst_ni)
        );
      SV
    end
    lines.concat(cpu_release_logic(domains, core_domain)) if core_domain
    lines.join("\n")
  end

  def cpu_release_logic(domains, core_domain)
    fabric = domains['fabric'] || fail_emit('static reset policy requires a fabric clock domain')
    core = domains[core_domain] || fail_emit("CPU references unknown reset domain #{core_domain}")
    lines = []
    ready = ['socgen_fabric_rst_ni']
    ordered_clock_domains(domains).each do |domain, _contract|
      next if domain == 'fabric'

      signal = "socgen_#{domain}_ready_fabric_ni"
      ready << signal
      lines << "  logic #{signal};"
      lines << <<~SV.chomp
        ocn_reset_sync i_socgen_#{domain}_ready_fabric_sync (
          .clk_i(#{fabric.fetch('clock_port')}), .arst_ni(socgen_#{domain}_rst_ni),
          .rst_ni(#{signal})
        );
      SV
    end
    lines << '  logic socgen_reset_prereq_ni;'
    lines << '  logic [3:0] socgen_cpu_release_q;'
    lines << '  logic socgen_cpu_release_rst_ni;'
    lines << "  assign socgen_reset_prereq_ni = #{ready.join(' & ')};"
    lines << <<~SV.chomp
      always_ff @(posedge #{fabric.fetch('clock_port')} or negedge socgen_reset_prereq_ni) begin
        if (!socgen_reset_prereq_ni)
          socgen_cpu_release_q <= '0;
        else
          socgen_cpu_release_q <= {socgen_cpu_release_q[2:0], 1'b1};
      end
    SV
    if core_domain == 'fabric'
      lines << '  assign socgen_cpu_release_rst_ni = socgen_cpu_release_q[3];'
    else
      lines << '  (* ASYNC_REG = "TRUE" *) logic [1:0] socgen_cpu_release_sync_q;'
      lines << <<~SV.chomp
        always_ff @(posedge #{core.fetch('clock_port')} or negedge socgen_#{core_domain}_rst_ni) begin
          if (!socgen_#{core_domain}_rst_ni)
            socgen_cpu_release_sync_q <= '0;
          else
            socgen_cpu_release_sync_q <= {socgen_cpu_release_sync_q[0], socgen_cpu_release_q[3]};
        end
        assign socgen_cpu_release_rst_ni = socgen_cpu_release_sync_q[1];
      SV
    end
    lines
  end

  def core_interrupt_logic(interrupts, instances, fragments, resolution, core_domain)
    declarations = []
    logic = []
    interrupts.each do |role, interrupt|
      width = interrupt.fetch('width')
      output = "#{role}_irq_o"
      cpu_signal = "socgen_cpu_#{role}_irq"
      source_domain = if role == 'external'
                        # The interrupt router always presents the PLIC target in the fabric domain.
                        'fabric'
                      else
                        instance_for_interrupt(instances, fragments, interrupt).fetch('clock_domain')
                      end
      if source_domain == core_domain
        declarations << "  logic [#{width - 1}:0] #{cpu_signal};"
        logic << "  assign #{cpu_signal} = #{output};"
        next
      end

      source_signal = "socgen_#{role}_irq_source_q"
      meta_signal = "#{cpu_signal}_meta"
      declarations << "  logic [#{width - 1}:0] #{source_signal};"
      declarations << "  (* ASYNC_REG = \"TRUE\" *) logic [#{width - 1}:0] #{meta_signal}, #{cpu_signal};"
      source_clock = clock_signal(source_domain, resolution)
      source_reset = reset_signal(source_domain, resolution)
      clock = clock_signal(core_domain, resolution)
      reset = reset_signal(core_domain, resolution)
      logic << <<~SV.chomp
        always_ff @(posedge #{source_clock} or negedge #{source_reset}) begin
          if (!#{source_reset})
            #{source_signal} <= '0;
          else
            #{source_signal} <= #{output};
        end
        always_ff @(posedge #{clock} or negedge #{reset}) begin
          if (!#{reset}) begin
            #{meta_signal} <= '0;
            #{cpu_signal} <= '0;
          end else begin
            #{meta_signal} <= #{source_signal};
            #{cpu_signal} <= #{meta_signal};
          end
        end
      SV
    end
    { declarations: declarations.join("\n"), logic: logic.join("\n") }
  end

  def core_clock_domain(ir)
    ir.fetch('masters').find { |entry| entry['name'] == 'core' }
      .fetch('endpoint').fetch('clock_domain', 'fabric')
  end

  def clock_reset_ports(resolution, mixed)
    declared = resolution.fetch('clock_domains', {})
    return ordered_clock_domains(declared).flat_map do |_name, domain|
      ["  input logic #{domain.fetch('clock_port')}", "  input logic #{domain.fetch('reset_port')}"]
    end.uniq unless declared.empty?

    domains = mixed ? %w[fabric apb ahb] : %w[fabric apb]
    domains.flat_map do |domain|
      ["  input logic #{clock_signal(domain)}", "  input logic #{reset_signal(domain)}"]
    end
  end

  def clock_reset_child_connections(resolution)
    declared = resolution.fetch('clock_domains', {})
    return [
      '.fabric_clk_i(fabric_clk_i)', '.fabric_rst_ni(fabric_rst_ni)',
      '.apb_clk_i(apb_clk_i)', '.apb_rst_ni(apb_rst_ni)'
    ] if declared.empty?

    ordered_clock_domains(declared).flat_map do |_name, domain|
      clock_port = domain.fetch('clock_port')
      reset_port = domain.fetch('reset_port')
      [".#{clock_port}(#{clock_port})", ".#{reset_port}(#{reset_port})"]
    end
  end

  def ordered_clock_domains(domains)
    domains.sort_by { |name, _domain| [name == 'fabric' ? 0 : 1, name] }
  end

  def external_targets(targets, instances, fragments)
    bound_targets = instances.map { |entry| entry.fetch('target') }
    explicit_bus_targets = fragments.flat_map(&:external_ports).filter_map do |port|
      port.fetch('name').delete_prefix('target_') if port['kind'] == 'bus'
    end
    targets.select do |target|
      name = target.fetch('name')
      !bound_targets.include?(name) || explicit_bus_targets.include?(name)
    end
  end

  def cpu_interrupt_contract(fragments)
    outputs = fragments.flat_map(&:interrupt_outputs)
    roles = %w[timer software external].to_h do |role|
      matches = outputs.select { |entry| entry['cpu_role'] == role }
      fail_emit("simple SoC requires exactly one #{role} CPU interrupt provider") unless matches.length == 1
      output = matches.fetch(0)
      fail_emit("#{role} CPU interrupt width must be positive") unless
        output['width'].is_a?(Integer) && output['width'].positive?
      [role, output]
    end
    fail_emit('timer and software interrupt widths must match') unless
      roles.fetch('timer').fetch('width') == roles.fetch('software').fetch('width')
    roles
  end

  def instance_for_interrupt(instances, fragments, interrupt)
    fragment_index = fragments.index { |fragment| fragment.interrupt_outputs.include?(interrupt) }
    fail_emit("cannot resolve interrupt provider #{interrupt.fetch('name')}") unless fragment_index
    instances.fetch(fragment_index)
  end

  def fail_emit(message)
    raise Error, message
  end
end
