# frozen_string_literal: true

module SocgenInterruptRouterEmitter
  class Error < StandardError; end

  module_function

  def emit(instances:, fragments:, plic:, fabric_domain: 'fabric', clock_resolver: nil, reset_resolver: nil)
    clock_resolver ||= method(:clock_signal)
    reset_resolver ||= method(:reset_signal)
    sources = fragments.flat_map(&:interrupt_outputs).select { |entry| entry['role'] == 'plic_source' }
    source_count = plic.dig('parameters', 'source_count')
    target_count = plic.dig('parameters', 'target_count')
    plic_domain = plic.fetch('clock_domain')
    assigned = sources.flat_map { |entry| entry.fetch('sources') }
    fail_emit('PLIC source 0 is reserved') if assigned.any?(&:zero?)
    fail_emit('duplicate PLIC source assignment') unless assigned.uniq.length == assigned.length
    fail_emit('PLIC source assignment exceeds source_count') if assigned.any? { |source| source > source_count }

    declarations = [
      "  logic [#{source_count - 1}:0] plic_sources, plic_level_edge;",
      "  logic [#{target_count - 1}:0] plic_irq_apb;",
      "  (* ASYNC_REG = \"TRUE\" *) logic [#{target_count - 1}:0] plic_irq_meta, plic_irq_sync;"
    ]
    synchronizers = []
    assignments = sources.map do |entry|
      signal = entry.fetch('signal')
      if entry.fetch('source_domain') != plic_domain
        sync = "#{signal}_plic_sync"
        meta = "#{signal}_plic_meta"
        declarations << "  (* ASYNC_REG = \"TRUE\" *) logic #{meta}, #{sync};"
        synchronizers << <<~SV.chomp
          always_ff @(posedge #{clock_resolver.call(plic_domain)} or negedge #{reset_resolver.call(plic_domain)}) begin
            if (!#{reset_resolver.call(plic_domain)}) begin #{meta} <= 1'b0; #{sync} <= 1'b0; end
            else begin #{meta} <= #{signal}; #{sync} <= #{meta}; end
          end
        SV
        signal = sync
      end
      source = entry.fetch('sources').fetch(0)
      "    plic_sources[#{source - 1}] = #{signal};"
    end
    # The priority comparison is combinational. Register its level before
    # crossing domains so the destination never samples a decoder glitch.
    target_irq = 'plic_irq_apb'
    if plic_domain != fabric_domain
      target_irq = 'plic_irq_source_q'
      declarations << "  logic [#{target_count - 1}:0] #{target_irq};"
      synchronizers << <<~SV.chomp
        always_ff @(posedge #{clock_resolver.call(plic_domain)} or negedge #{reset_resolver.call(plic_domain)}) begin
          if (!#{reset_resolver.call(plic_domain)}) plic_irq_source_q <= '0;
          else plic_irq_source_q <= plic_irq_apb;
        end
      SV
    end
    logic = <<~SV
      always_comb begin
        plic_sources = '0;
        plic_level_edge = '0;
      #{assignments.join("\n")}
      end
      #{synchronizers.join("\n")}
      always_ff @(posedge #{clock_resolver.call(fabric_domain)} or negedge #{reset_resolver.call(fabric_domain)}) begin
        if (!#{reset_resolver.call(fabric_domain)}) begin
          plic_irq_meta <= '0;
          plic_irq_sync <= '0;
        end else begin
          plic_irq_meta <= #{target_irq};
          plic_irq_sync <= plic_irq_meta;
        end
      end
      assign external_irq_o = plic_irq_sync;
    SV
    { declarations: declarations.uniq, logic: logic }
  rescue KeyError => error
    fail_emit("interrupt routing is missing #{error.key}")
  end

  def clock_signal(domain)
    case domain
    when 'fabric', 'axi', 'memory' then 'fabric_clk_i'
    when 'apb', 'peripheral' then 'apb_clk_i'
    when 'ahb' then 'ahb_clk_i'
    else fail_emit("unsupported IRQ clock domain #{domain}")
    end
  end

  def reset_signal(domain)
    case domain
    when 'fabric', 'axi', 'memory' then 'fabric_rst_ni'
    when 'apb', 'peripheral' then 'apb_rst_ni'
    when 'ahb' then 'ahb_rst_ni'
    else fail_emit("unsupported IRQ reset domain #{domain}")
    end
  end

  def fail_emit(message)
    raise Error, message
  end
end
