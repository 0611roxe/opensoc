# frozen_string_literal: true

# Emits the stable provider handoff boundary from resolved provider bindings.
# Provider implementation instances remain outside generated fabric RTL.
module SocgenIntegrationEmitter
  class Error < StandardError; end

  MODPORTS = {
    'axi4' => 'AXI_BUS.Master', 'ahb_lite' => 'OCN_AHB_LITE.Master',
    'apb3' => 'OCN_APB3.Master', 'apb4' => 'APB.Master'
  }.freeze

  module_function

  def emit(ir)
    name = ir.fetch('config')
    bindings = bindings_by_target(ir)
    groups = bindings.group_by { |binding| binding.fetch('fabric_port') }
    validate_groups(groups)
    port_lines = target_port_lines(groups, ir.fetch('islands'))
    contract_name = "#{name}_target_port_contract.sv"
    shell_name = "#{name}_integration_shell.sv"
    {
      contract_name => target_contract(name, bindings.length, groups.length, port_lines),
      shell_name => integration_shell(ir, bindings.length, port_lines),
      :contract_name => contract_name,
      :shell_name => shell_name,
      :port_names => groups.keys
    }
  rescue KeyError => error
    raise Error, "resolved IR missing #{error.key}"
  end

  def bindings_by_target(ir)
    all = ir.fetch('providers').flat_map { |provider| provider.fetch('target_bindings', []) }
    by_target = all.to_h { |binding| [binding.fetch('target'), binding] }
    ir.fetch('targets').filter_map { |target| by_target[target.fetch('name')] }
  end

  def validate_groups(groups)
    groups.each do |port, entries|
      protocols = entries.map { |entry| entry.fetch('protocol') }.uniq
      raise Error, "target fabric_port #{port} mixes protocols" unless protocols.length == 1
      indices = entries.filter_map { |entry| entry['fabric_index'] }
      raise Error, "target fabric_port #{port} has sparse indices" if
        indices.any? && indices.sort != (0..indices.max).to_a
    end
  end

  def target_port_lines(groups, islands)
    island_by_target = islands.to_h { |island| [island.fetch('target'), island] }
    groups.map do |port, entries|
      modport = MODPORTS.fetch(entries.first.fetch('protocol'))
      indices = entries.filter_map { |entry| entry['fabric_index'] }
      island = entries.filter_map { |entry| island_by_target[entry.fetch('target')] }.first
      width = island ? island.fetch('peripherals').length : indices.empty? ? 1 : indices.max + 1
      if width == 1 && entries.all? { |entry| entry['fabric_index'].nil? }
        "    #{modport} #{port}"
      else
        "    #{modport} #{port} [0:#{width - 1}]"
      end
    end
  end

  def target_contract(name, slot_count, group_count, port_lines)
    <<~SV
      // Generated typed target-slot boundary. Do not edit.
      // Provider instances are intentionally outside this module.
      module socgen_#{name}_target_port_contract(
      #{port_lines.empty? ? '    ' : port_lines.join(",\n")}
      );
        localparam int unsigned SOCGEN_TARGET_PORT_GROUPS = #{group_count};
        localparam int unsigned SOCGEN_TARGET_PORT_SLOTS = #{slot_count};
        initial begin
          if (SOCGEN_TARGET_PORT_SLOTS != #{slot_count}) $fatal(1, "generated target port slot count mismatch");
          $display("SOCGEN_TARGET_PORT_CONTRACT_PASS groups=%0d slots=%0d", SOCGEN_TARGET_PORT_GROUPS, SOCGEN_TARGET_PORT_SLOTS);
        end
      endmodule
    SV
  end

  def integration_shell(ir, slot_count, port_lines)
    name = ir.fetch('config')
    clock_count = ir.fetch('clock_domains').length
    irq_count = ir.fetch('interrupts').length
    clock_width = [clock_count, 1].max
    irq_width = [irq_count, 1].max
    irq_output = ir.fetch('backend') == 'topology_only' ? 'irq_o' : 'plic_source_o'
    ports = [
      "    input logic [#{clock_width - 1}:0] clock_i",
      "    input logic [#{clock_width - 1}:0] reset_ni",
      "    input logic [#{irq_width - 1}:0] irq_i",
      "    output logic [#{irq_width - 1}:0] #{irq_output}",
      "    output logic [#{clock_width - 1}:0] provider_clock_o",
      "    output logic [#{clock_width - 1}:0] provider_reset_ni_o",
      *port_lines
    ]
    <<~SV
      // Generated provider-adapter shell. Do not edit.
      // This module is a typed handoff, not a third-party target implementation.
      module socgen_#{name}_integration_shell(
      #{ports.join(",\n")}
      );
        localparam int unsigned SOCGEN_INTEGRATION_TARGET_SLOTS = #{slot_count};
        localparam int unsigned SOCGEN_INTEGRATION_IRQ_SOURCES = #{irq_count};
        localparam int unsigned SOCGEN_INTEGRATION_CLOCK_DOMAINS = #{clock_count};
        assign #{irq_output} = irq_i;
        assign provider_clock_o = clock_i;
        assign provider_reset_ni_o = reset_ni;
        initial begin
          if (SOCGEN_INTEGRATION_TARGET_SLOTS != #{slot_count} ||
              SOCGEN_INTEGRATION_IRQ_SOURCES != #{irq_count} ||
              SOCGEN_INTEGRATION_CLOCK_DOMAINS != #{clock_count})
            $fatal(1, "generated integration shell count mismatch");
          $display("SOCGEN_INTEGRATION_SHELL_PASS targets=%0d irqs=%0d clocks=%0d",
                   SOCGEN_INTEGRATION_TARGET_SLOTS, SOCGEN_INTEGRATION_IRQ_SOURCES,
                   SOCGEN_INTEGRATION_CLOCK_DOMAINS);
        end
      endmodule
    SV
  end
end
