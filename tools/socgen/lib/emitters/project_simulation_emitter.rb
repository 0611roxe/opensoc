# frozen_string_literal: true

# Emits a schema-2 simulation harness from the resolved project and Fragment
# ABI. It contains no fixed address or concrete peripheral type knowledge.
require_relative '../contracts/simulation_contract'
require 'pathname'

module SocgenProjectSimulationEmitter
  class Error < StandardError; end

  module_function

  MASTER_SCOREBOARD = File.expand_path('../../../../sim/tb/socgen/socgen_tb_master_scoreboard.sv', __dir__)
  CLOCK_RESET = File.expand_path('../../../../sim/tb/socgen/socgen_tb_clock_reset.sv', __dir__)
  MEMORY = File.expand_path('../../../../sim/tb/socgen/socgen_tb_memory.sv', __dir__)
  AXI_MONITOR = File.expand_path('../../../../sim/tb/socgen/socgen_tb_axi_monitor.sv', __dir__)
  FINISH_CHECKER = File.expand_path('../../../../sim/tb/socgen/socgen_tb_finish_checker.sv', __dir__)
  SHARED_SOURCES = [CLOCK_RESET, MASTER_SCOREBOARD, MEMORY, AXI_MONITOR, FINISH_CHECKER].freeze

  def emit(ir, fragment_contracts)
    resolution = ir.dig('source_contract', 'project_resolution') || {}
    return { files: {}, simulation_names: [] } unless resolution['project_schema'] == 2
    fail_emit('schema-2 simulation requires a bound master fragment') unless fragment_contracts['master']

    name = ir.fetch('config')
    config_name = "#{name}_tb_config_pkg.sv"
    file_name = "#{name}_tb_bindings.sv"
    module_name = "socgen_#{name}_sim_top"
    simulation_contract = SocgenSimulationContract.build(ir, fragment_contracts)
    package_module = "socgen_#{name}_tb_config_pkg"
    contents = render(ir, resolution, fragment_contracts, module_name, simulation_contract, package_module)
    files = {
      config_name => render_config_package(ir, simulation_contract, package_module),
      file_name => contents
    }
    simulation_names = [config_name, file_name]
    simulation_sources = SHARED_SOURCES.map { |path| repository_source(path) }
    { files: files, simulation_names: simulation_names,
      simulation_sources: simulation_sources,
      smoke_name: file_name,
      module_name: module_name }
  rescue KeyError => error
    fail_emit("simulation contract is missing #{error.key}")
  end

  def render(ir, resolution, contracts, module_name, simulation_contract, package_module)
    return render_external_axi(ir, resolution, contracts, module_name, simulation_contract) if
      simulation_contract.dig('run', 'mode') == 'external_axi'

    domains = resolution.fetch('clock_domains')
    providers = contracts.fetch('providers')
    master = contracts.fetch('master')
    scalar_ports = simulation_contract.fetch('external_ports')
    validate_scalar_ports!(scalar_ports)
    external_targets = simulation_contract.fetch('memories').map do |memory|
      ir.fetch('targets').find { |target| target.fetch('name') == memory.fetch('target') } ||
        fail_emit("simulation memory target #{memory['target']} is absent from resolved IR")
    end
    external_targets.each do |target|
      fail_emit("simulation memory target #{target['name']} must use AXI4") unless
        target.dig('endpoint', 'protocol') == 'axi4'
    end
    boot_target = simulation_contract.dig('firmware', 'boot_target')
    mailbox = mailbox_contract(ir, simulation_contract)
    timeout = simulation_contract.dig('run', 'timeout_cycles')
    default_seed = simulation_contract.dig('run', 'seed')
    cpu = resolution.fetch('cpu')

    domain_logic, reset_deasserted = clock_reset_logic(simulation_contract)
    reset_trigger_logic = runtime_reset_trigger_logic(resolution, external_targets)
    driven_inputs = []
    pin_inputs, pin_logic = pin_connection_logic(simulation_contract)
    fail_emit('pin connection conflicts with a peripheral model input') unless (driven_inputs & pin_inputs).empty?
    driven_inputs += pin_inputs
    scalar_logic = scalar_ports.sort_by { |port| port.fetch('name') }.flat_map do |port|
      scalar_port_logic(port, cpu, driven_inputs: driven_inputs)
    end
    scalar_logic.concat(pin_logic)
    irq_widths = interrupt_widths(providers)
    target_logic = external_targets.flat_map { |target| target_declarations(ir, target, boot_target) }
    connections = domain_connections(domains) + scalar_ports.sort_by { |port| port.fetch('name') }.map do |port|
      ".#{port.fetch('name')}(#{port.fetch('name')})"
    end
    connections += [
      '.timer_irq_o(timer_irq)', '.software_irq_o(software_irq)', '.external_irq_o(external_irq)'
    ]
    connections.concat(external_targets.map { |target| ".target_#{target.fetch('name')}(target_#{target.fetch('name')})" })
    mailbox_target_name = simulation_contract.dig('observers', 'mailbox', 'target')
    memory_instances = external_targets.map do |target|
      memory_instance(ir, resolution, target, boot_target,
                      random_controls: target.fetch('name') == mailbox_target_name)
    end
    outstanding = external_targets.map do |target|
      signal = "target_#{target.fetch('name')}"
      "#{signal}.aw_valid || #{signal}.w_valid || #{signal}.b_valid || #{signal}.ar_valid || #{signal}.r_valid"
    end.join(' || ')
    counters = external_targets.flat_map do |target|
      name = target.fetch('name')
      ["write_bursts_#{name}", "read_bursts_#{name}", "write_beats_#{name}", "read_beats_#{name}"]
    end
    master_count = ir.fetch('masters').length
    target_count = ir.fetch('targets').length
    local_id_width = ir.dig('fabric', 'local_id_width')
    mailbox_target = external_targets.find { |target| target.fetch('name') == mailbox_target_name }
    fail_emit("mailbox target #{mailbox_target_name} is not an external AXI memory") unless mailbox_target
    mailbox_signal = "target_#{mailbox_target.fetch('name')}"
    target_id_width = mailbox_target.dig('endpoint', 'id_width')
    prefix_width = target_id_width - local_id_width
    fail_emit('target ID width is smaller than local ID width') if prefix_width.negative?
    active_ports = scalar_ports.select { |port| port.fetch('name').end_with?('_master_active_o') }
    request_ports = scalar_ports.select { |port| port.fetch('name').match?(/_dma_(tx|rx)_request_o\z/) }
    special_declarations = active_ports.map do |port|
      "  int unsigned activity_cycles_#{port.fetch('name')} = 0, activity_rises_#{port.fetch('name')} = 0;\n" \
        "  logic activity_previous_#{port.fetch('name')} = 1'b0;"
    end
    special_declarations.concat(request_ports.map do |port|
      "  int unsigned request_cycles_#{port.fetch('name')} = 0, request_rises_#{port.fetch('name')} = 0;\n" \
        "  logic request_previous_#{port.fetch('name')} = 1'b0;"
    end)
    special_observers = active_ports.map do |port|
      name = port.fetch('name')
      "      if (#{name}) activity_cycles_#{name} <= activity_cycles_#{name} + 1;\n" \
        "      if (#{name} && !activity_previous_#{name}) activity_rises_#{name} <= activity_rises_#{name} + 1;\n" \
        "      activity_previous_#{name} <= #{name};"
    end
    special_observers.concat(request_ports.map do |port|
      name = port.fetch('name')
      "      if (#{name}) request_cycles_#{name} <= request_cycles_#{name} + 1;\n" \
        "      if (#{name} && !request_previous_#{name}) request_rises_#{name} <= request_rises_#{name} + 1;\n" \
        "      request_previous_#{name} <= #{name};"
    end)
    special_resets = active_ports.flat_map do |port|
      name = port.fetch('name')
      ["activity_cycles_#{name} <= 0;", "activity_rises_#{name} <= 0;",
       "activity_previous_#{name} <= 1'b0;"]
    end
    special_resets.concat(request_ports.flat_map do |port|
      name = port.fetch('name')
      ["request_cycles_#{name} <= 0;", "request_rises_#{name} <= 0;",
       "request_previous_#{name} <= 1'b0;"]
    end)
    require_special_activity = simulation_contract.dig('run', 'require_special_activity')
    required_activity = (require_special_activity ? active_ports : []).map do |port|
      "activity_cycles_#{port.fetch('name')} == 0 || activity_rises_#{port.fetch('name')} == 0"
    end
    required_requests = !require_special_activity || request_ports.empty? ? [] : [request_ports.map do |port|
      "request_rises_#{port.fetch('name')}"
    end.join(' + ') + ' == 0']
    master_expectations = simulation_contract.fetch('master_expectations')
    # The threshold arrays are unpacked [0:NumMasters-1] and therefore follow
    # contract order. Packed metric arrays assign left-to-right from the highest
    # index, so only those aggregate literals need the reverse ordering.
    master_min_accepted_values = master_expectations.map { |entry| entry.fetch('min_accepted') }.join(', ')
    master_min_completed_values = master_expectations.map { |entry| entry.fetch('min_completed') }.join(', ')
    master_max_response_errors_values = master_expectations.reverse.map { |entry| entry.fetch('max_response_errors') }.join(', ')
    master_max_decerr_values = master_expectations.reverse.map { |entry| entry.fetch('max_decerr') }.join(', ')
    master_threshold_overrides = master_expectations.flat_map do |expectation|
      index = expectation.fetch('index')
      checks = []
      checks << "master_min_accepted[#{index}] < #{expectation.fetch('min_accepted')}" if
        expectation.fetch('min_accepted').positive?
      checks << "master_min_completed[#{index}] < #{expectation.fetch('min_completed')}" if
        expectation.fetch('min_completed').positive?
      lines = [
        "void'($value$plusargs(\"SOCGEN_MIN_ACCEPTED_#{index}=%d\", master_min_accepted[#{index}]));",
        "void'($value$plusargs(\"SOCGEN_MIN_COMPLETED_#{index}=%d\", master_min_completed[#{index}]));"
      ]
      lines << "if (#{checks.join(' || ')}) $fatal(1, \"SOCGEN_PROJECT_BOOT_FAIL master threshold override cannot lower contract index=#{index}\");" unless checks.empty?
      lines
    end
    metric_failure = (required_activity + required_requests +
                      ['memory_id_error_count != 0']).join(' || ')
    overlap_report = '0'
    interleave_report = '0'
    master_reports = master_expectations.map do |expectation|
      index = expectation.fetch('index')
      name = expectation.fetch('name')
      "$display(\"SOCGEN_MASTER_OBSERVER name=#{name} index=#{index} required=#{expectation.fetch('required') ? 1 : 0} accepted=%0d completed=%0d outstanding=%0d hwm=%0d command_stall=%0d response_stall=%0d wait_max=%0d service_gap=%0d response_errors=%0d decerr=%0d overflow=%0b\", master_accepted_count[#{index}], master_completed_count[#{index}], master_outstanding[#{index}], master_outstanding_hwm[#{index}], master_command_stall_cycles[#{index}], master_response_stall_cycles[#{index}], master_command_wait_max[#{index}], master_max_service_gap[#{index}], master_response_error_count[#{index}], decerr_count[#{index}], master_overflow_status[#{index}]);"
    end
    active_cycles_sum = active_ports.empty? ? '0' : active_ports.map do |port|
      "activity_cycles_#{port.fetch('name')}"
    end.join(' + ')
    active_rises_sum = active_ports.empty? ? '0' : active_ports.map do |port|
      "activity_rises_#{port.fetch('name')}"
    end.join(' + ')
    request_rises_sum = request_ports.empty? ? '0' : request_ports.map do |port|
      "request_rises_#{port.fetch('name')}"
    end.join(' + ')
    uart_tx = simulation_contract.dig('observers', 'console', 'tx_port')
    reference_domain = simulation_contract.dig('run', 'reference_clock_domain')
    fabric = domains.fetch(reference_domain)
    fabric_clock = fabric.fetch('clock_port')
    fabric_reset = fabric.fetch('reset_port')
    fabric_deasserted = fabric.fetch('reset_active') == 'high' ? "!#{fabric_reset}" : fabric_reset
    <<~SV
      `timescale 1ns/1ps
      `ifndef SOCGEN_PROJECT_FIRMWARE_MEM
      `define SOCGEN_PROJECT_FIRMWARE_MEM ""
      `endif
      // Generated schema-2 simulation harness. Do not edit.
      module #{module_name};
        import #{package_module}::*;
      #{domain_logic.join("\n")}
      #{reset_trigger_logic.join("\n")}
      #{scalar_logic.join("\n")}
        logic [#{irq_widths.fetch('timer') - 1}:0] timer_irq;
        logic [#{irq_widths.fetch('software') - 1}:0] software_irq;
        logic [#{irq_widths.fetch('external') - 1}:0] external_irq;
        int unsigned uart_start_count = 0;
        int unsigned simulation_seed = TbDefaultSeed;
        logic saw_timer_irq = 1'b0, saw_software_irq = 1'b0, saw_external_irq = 1'b0;
        logic fabric_idle;
        logic [#{master_count - 1}:0][31:0] decerr_count, master_cdc_high_water;
        logic [#{master_count - 1}:0][31:0] master_accepted_count, master_completed_count;
        logic [#{master_count - 1}:0][31:0] master_outstanding, master_outstanding_hwm;
        logic [#{master_count - 1}:0][31:0] master_command_stall_cycles, master_response_stall_cycles;
        logic [#{master_count - 1}:0][31:0] master_command_wait_max, master_max_service_gap;
        logic [#{master_count - 1}:0][31:0] master_response_error_count;
        logic [#{master_count - 1}:0] master_overflow_status;
        int unsigned master_min_accepted [0:#{master_count - 1}] = '{#{master_min_accepted_values}};
        int unsigned master_min_completed [0:#{master_count - 1}] = '{#{master_min_completed_values}};
        logic [#{master_count - 1}:0][31:0] master_max_response_errors = '{#{master_max_response_errors_values}};
        logic [#{master_count - 1}:0][31:0] master_max_decerr = '{#{master_max_decerr_values}};
        logic [#{master_count - 1}:0][31:0] scoreboard_min_accepted, scoreboard_min_completed;
        logic master_scoreboard_failure;
        logic [31:0] master_scoreboard_failure_index, master_scoreboard_failure_reason;
        logic finish_pass, finish_failure;
        logic [31:0] finish_failure_reason;
        logic [#{target_count - 1}:0][31:0] target_cdc_high_water, target_queue_high_water;
        logic [#{master_count - 1}:0][31:0] memory_master_accept_count;
        logic [31:0] memory_id_error_count, memory_wait_max;
        logic memory_random_wait_enable = 1'b0;
        int unsigned memory_random_wait_seed = #{default_seed};
        logic [1:0] memory_random_wait_mode = 2'b00;
        logic post_reset_mailbox_write_pending = 1'b0;
        logic post_reset_mailbox_write_seen = 1'b0;
        logic [#{target_id_width - 1}:0] post_reset_mailbox_write_id = '0;
      #{special_declarations.join("\n")}
      #{target_logic.join("\n")}

        socgen_#{ir.fetch('config')}_design_top i_dut (
          #{(connections + ['.fabric_idle_o(fabric_idle)', '.decerr_count_o(decerr_count)',
                             '.master_accepted_count_o(master_accepted_count)',
                             '.master_completed_count_o(master_completed_count)',
                             '.master_outstanding_o(master_outstanding)',
                             '.master_outstanding_hwm_o(master_outstanding_hwm)',
                             '.master_command_stall_cycles_o(master_command_stall_cycles)',
                             '.master_response_stall_cycles_o(master_response_stall_cycles)',
                             '.master_overflow_status_o(master_overflow_status)',
                             '.master_command_wait_max_o(master_command_wait_max)',
                             '.master_max_service_gap_o(master_max_service_gap)',
                             '.master_response_error_count_o(master_response_error_count)',
                             '.master_cdc_high_water_o(master_cdc_high_water)',
                             '.target_cdc_high_water_o(target_cdc_high_water)',
                             '.target_queue_high_water_o(target_queue_high_water)']).join(",\n      ")}
        );
      #{memory_instances.join("\n")}

        always_comb begin
          for (int unsigned master = 0; master < #{master_count}; master++) begin
            scoreboard_min_accepted[master] = master_min_accepted[master];
            scoreboard_min_completed[master] = master_min_completed[master];
          end
        end

        socgen_tb_master_scoreboard #(.NumMasters(TbNumMasters)) i_master_scoreboard (
          .accepted_i(master_accepted_count), .completed_i(master_completed_count),
          .outstanding_i(master_outstanding), .response_error_i(master_response_error_count),
          .decerr_i(decerr_count), .overflow_i(master_overflow_status),
          .min_accepted_i(scoreboard_min_accepted), .min_completed_i(scoreboard_min_completed),
          .max_response_errors_i(master_max_response_errors), .max_decerr_i(master_max_decerr),
          .failure_o(master_scoreboard_failure), .failure_master_o(master_scoreboard_failure_index),
          .failure_reason_o(master_scoreboard_failure_reason));

        socgen_tb_axi_monitor #(
          .NumMasters(TbNumMasters), .LocalIdWidth(TbLocalIdWidth)
        ) i_mailbox_axi_monitor (
          .clk_i(#{fabric_clock}), .rst_ni(#{fabric_deasserted}), .axi(#{mailbox_signal}),
          .accepted_by_master_o(memory_master_accept_count),
          .id_error_count_o(memory_id_error_count), .command_wait_max_o(memory_wait_max));

        socgen_tb_finish_checker i_finish_checker (
          .mailbox_i(#{mailbox.fetch('expression')}),
          .pass_value_i(TbPassValue),
          .fail_value_i(TbFailValue),
          .outstanding_i(#{outstanding.empty? ? "1'b0" : outstanding}),
          .observation_failure_i(uart_start_count == 0 || !saw_timer_irq ||
                                 !saw_software_irq || !saw_external_irq),
          .fabric_idle_i(fabric_idle), .metric_failure_i(#{metric_failure}),
          .master_scoreboard_failure_i(master_scoreboard_failure),
          .pass_o(finish_pass), .failure_o(finish_failure), .failure_reason_o(finish_failure_reason));

        always @(negedge #{uart_tx} or posedge socgen_runtime_reset_active) begin
          if (socgen_runtime_reset_active)
            uart_start_count <= 0;
          else if (#{fabric_deasserted})
            uart_start_count <= uart_start_count + 1;
        end
        always @(posedge #{fabric_clock} or posedge socgen_runtime_reset_active) begin
          if (socgen_runtime_reset_active) begin
            saw_timer_irq <= 1'b0;
            saw_software_irq <= 1'b0;
            saw_external_irq <= 1'b0;
      #{special_resets.map { |line| "      #{line}" }.join("\n")}
          end else if (#{fabric_deasserted}) begin
            saw_timer_irq <= saw_timer_irq || (|timer_irq);
            saw_software_irq <= saw_software_irq || (|software_irq);
            saw_external_irq <= saw_external_irq || (|external_irq);
      #{special_observers.join("\n")}
          end
        end
        always @(posedge #{fabric_clock} or posedge socgen_runtime_reset_active) begin
          if (socgen_runtime_reset_active) begin
            post_reset_mailbox_write_pending <= 1'b0;
            post_reset_mailbox_write_seen <= 1'b0;
            post_reset_mailbox_write_id <= '0;
          end
          else if (socgen_runtime_reset_done && #{mailbox_signal}.aw_valid && #{mailbox_signal}.aw_ready &&
                   #{mailbox_signal}.aw_addr == 32'h#{format('%08x', mailbox.fetch('address'))}) begin
            post_reset_mailbox_write_pending <= 1'b1;
            post_reset_mailbox_write_id <= #{mailbox_signal}.aw_id;
          end else if (post_reset_mailbox_write_pending && #{mailbox_signal}.b_valid &&
                       #{mailbox_signal}.b_ready &&
                       #{mailbox_signal}.b_id == post_reset_mailbox_write_id) begin
            post_reset_mailbox_write_pending <= 1'b0;
            post_reset_mailbox_write_seen <= 1'b1;
          end
        end

        initial begin
          void'($value$plusargs("SOCGEN_SEED=%d", simulation_seed));
          void'($value$plusargs("SOCGEN_RANDOM_WAIT=%d", memory_random_wait_enable));
          void'($value$plusargs("SOCGEN_RANDOM_WAIT_SEED=%d", memory_random_wait_seed));
          void'($value$plusargs("SOCGEN_RANDOM_WAIT_MODE=%d", memory_random_wait_mode));
      #{master_threshold_overrides.map { |line| "    #{line}" }.join("\n")}
          wait (#{reset_deasserted});
          for (int unsigned cycle = 0; cycle < TbTimeoutCycles; cycle++) begin
            @(posedge #{fabric_clock});
            if (finish_failure && finish_failure_reason == 1) begin
              $fatal(1, "SOCGEN_PROJECT_BOOT_FAIL mailbox=%08x stage=%08x got=%08x expected=%08x",
                     #{mailbox.fetch('expression')}, #{mailbox.fetch('stage_expression')},
                     #{mailbox.fetch('got_expression')}, #{mailbox.fetch('expected_expression')});
            end
            if (#{mailbox.fetch('expression')} == TbPassValue &&
                (!socgen_runtime_reset_requested ||
                 (socgen_runtime_reset_done && post_reset_mailbox_write_seen))) begin
              for (int unsigned drain = 0;
                   drain < 4096 && (!fabric_idle || #{outstanding.empty? ? "1'b0" : outstanding});
                   drain++) @(posedge #{fabric_clock});
              if (finish_failure && finish_failure_reason == 2)
                $fatal(1, "SOCGEN_PROJECT_BOOT_FAIL outstanding transaction after drain");
              if (finish_failure && finish_failure_reason == 3)
                $fatal(1, "SOCGEN_PROJECT_BOOT_FAIL observation uart=%0d irq=%0b/%0b/%0b",
                       uart_start_count, saw_timer_irq, saw_software_irq, saw_external_irq);
              if (finish_failure && finish_failure_reason == 4)
                $fatal(1, "SOCGEN_PROJECT_BOOT_FAIL fabric_idle=%0b id_errors=%0d active=%0d/%0d overlap=%0d interleave=%0d requests=%0d cdc_hwm=%0d wait_max=%0d",
                       fabric_idle, memory_id_error_count, #{active_cycles_sum}, #{active_rises_sum},
                       #{overlap_report}, #{interleave_report}, #{request_rises_sum}, |master_cdc_high_water, memory_wait_max);
              if (finish_failure && finish_failure_reason == 5)
                $fatal(1, "SOCGEN_PROJECT_BOOT_FAIL master_index=%0d scoreboard_reason=%0d accepted=%0d completed=%0d outstanding=%0d response_errors=%0d/%0d decerr=%0d/%0d",
                       master_scoreboard_failure_index, master_scoreboard_failure_reason,
                       master_accepted_count[master_scoreboard_failure_index],
                       master_completed_count[master_scoreboard_failure_index],
                       master_outstanding[master_scoreboard_failure_index],
                       master_response_error_count[master_scoreboard_failure_index],
                       master_max_response_errors[master_scoreboard_failure_index],
                       decerr_count[master_scoreboard_failure_index],
                       master_max_decerr[master_scoreboard_failure_index]);
              if (!finish_pass)
                $fatal(1, "SOCGEN_PROJECT_BOOT_FAIL unknown finish reason=%0d", finish_failure_reason);
      #{master_reports.map { |line| "        #{line}" }.join("\n")}
              $display("SOCGEN_PROJECT_BOOT_PASS config=#{ir.fetch('config')} seed=%0d cycles=%0d uart=%0d irq=plic+software+timer mailbox=%08x transactions=%0d all_master_observer=1 id_errors=%0d active=%0d/%0d overlap=%0d interleave=%0d requests=%0d cdc_hwm=%0d wait_max=%0d runtime_reset=%0d/%0d restart_write=%0d",
                       simulation_seed, cycle, uart_start_count, #{mailbox.fetch('expression')}, #{counters.join(' + ')},
                       memory_id_error_count, #{active_cycles_sum}, #{active_rises_sum}, #{overlap_report}, #{interleave_report}, #{request_rises_sum},
                       |master_cdc_high_water, memory_wait_max,
                       socgen_runtime_reset_done, socgen_runtime_reset_requested,
                       post_reset_mailbox_write_seen);
              $finish;
            end
          end
          if (#{mailbox.fetch('expression')} != 32'h#{format('%08x', mailbox.fetch('pass_value'))}) begin
      #{master_reports.map { |line| "      #{line}" }.join("\n")}
            $fatal(1, "SOCGEN_PROJECT_BOOT_TIMEOUT cycles=#{timeout} mailbox=%08x stage=%08x got=%08x expected=%08x fabric_idle=%0b",
                   #{mailbox.fetch('expression')}, #{mailbox.fetch('stage_expression')},
                   #{mailbox.fetch('got_expression')}, #{mailbox.fetch('expected_expression')}, fabric_idle);
          end
        end
      endmodule
    SV
  end

  def render_external_axi(ir, resolution, contracts, module_name, simulation_contract)
    domains = resolution.fetch('clock_domains')
    providers = contracts.fetch('providers')
    master = contracts.fetch('master')
    endpoint = master.fetch('bus_endpoints').find { |entry| entry['direction'] == 'external_initiator' }
    fail_emit('external AXI simulation lacks an external initiator endpoint') unless endpoint
    fail_emit('external AXI runtime requires AXI4') unless endpoint.fetch('protocol') == 'axi4'
    scalar_ports = simulation_contract.fetch('external_ports')
    validate_scalar_ports!(scalar_ports)
    external_targets = simulation_contract.fetch('memories').map do |memory|
      ir.fetch('targets').find { |target| target.fetch('name') == memory.fetch('target') } ||
        fail_emit("simulation memory target #{memory['target']} is absent from resolved IR")
    end
    external_targets.each do |target|
      fail_emit("simulation memory target #{target['name']} must use AXI4") unless
        target.dig('endpoint', 'protocol') == 'axi4'
    end
    data_memory = simulation_contract.fetch('memories').find { |memory| memory.fetch('role') == 'data' }
    fail_emit('external AXI runtime requires one data memory') unless data_memory
    data_region = ir.fetch('regions').select { |region| region.fetch('target') == data_memory.fetch('target') }
                    .max_by { |region| region.fetch('end') - region.fetch('start') }
    fail_emit('external AXI data memory lacks an address region') unless data_region
    probe_address = unmapped_probe_address(ir)
    timeout = simulation_contract.dig('run', 'timeout_cycles')
    default_seed = simulation_contract.dig('run', 'seed')
    cpu = resolution.fetch('cpu')
    domain_logic, reset_deasserted = clock_reset_logic(simulation_contract)
    driven_inputs, pin_logic = pin_connection_logic(simulation_contract)
    scalar_logic = scalar_ports.sort_by { |port| port.fetch('name') }.flat_map do |port|
      scalar_port_logic(port, cpu, driven_inputs: driven_inputs)
    end
    scalar_logic.concat(pin_logic)
    irq_widths = interrupt_widths(providers)
    target_logic = external_targets.flat_map do |target|
      target_declarations(ir, target, simulation_contract.dig('firmware', 'boot_target'))
    end
    connections = domain_connections(domains) + scalar_ports.sort_by { |port| port.fetch('name') }.map do |port|
      ".#{port.fetch('name')}(#{port.fetch('name')})"
    end
    connections += [
      '.master_core(master_core)', '.timer_irq_o(timer_irq)', '.software_irq_o(software_irq)',
      '.external_irq_o(external_irq)'
    ]
    connections.concat(external_targets.map { |target| ".target_#{target.fetch('name')}(target_#{target.fetch('name')})" })
    boot_target = simulation_contract.dig('firmware', 'boot_target')
    memory_instances = external_targets.map do |target|
      memory_instance(ir, resolution, target, boot_target, controls: true)
    end
    outstanding = ([
      'master_core.aw_valid', 'master_core.w_valid', 'master_core.b_valid',
      'master_core.ar_valid', 'master_core.r_valid'
    ] + external_targets.flat_map do |target|
      signal = "target_#{target.fetch('name')}"
      ["#{signal}.aw_valid", "#{signal}.w_valid", "#{signal}.b_valid", "#{signal}.ar_valid", "#{signal}.r_valid"]
    end).join(' || ')
    counters = external_targets.flat_map do |target|
      name = target.fetch('name')
      ["write_bursts_#{name}", "read_bursts_#{name}", "write_beats_#{name}", "read_beats_#{name}"]
    end
    reference_domain = simulation_contract.dig('run', 'reference_clock_domain')
    fabric = domains.fetch(reference_domain)
    fabric_clock = fabric.fetch('clock_port')
    fabric_reset = fabric.fetch('reset_port')
    fabric_reset_ni = fabric.fetch('reset_active') == 'high' ? "~#{fabric_reset}" : fabric_reset
    driver_module = "socgen_#{ir.fetch('config')}_external_axi_driver"

    top = <<~SV
      `timescale 1ns/1ps
      `ifndef SOCGEN_PROJECT_FIRMWARE_MEM
      `define SOCGEN_PROJECT_FIRMWARE_MEM ""
      `endif
      // Generated schema-2 external AXI transaction harness. Do not edit.
      module #{module_name};
        import axi_pkg::*;
      #{domain_logic.join("\n")}
        assign socgen_runtime_reset_triggers = '0;
      #{scalar_logic.join("\n")}
        logic [#{irq_widths.fetch('timer') - 1}:0] timer_irq;
        logic [#{irq_widths.fetch('software') - 1}:0] software_irq;
        logic [#{irq_widths.fetch('external') - 1}:0] external_irq;
        logic memory_error_enable;
        logic [31:0] memory_error_address, memory_error_mask;
        logic driver_done, driver_pass;
        int unsigned driver_checks, driver_b_stalls, driver_r_stalls;
        int unsigned simulation_seed = #{default_seed};
        AXI_BUS #(.AXI_ADDR_WIDTH(#{endpoint.fetch('address_width')}),
                  .AXI_DATA_WIDTH(#{endpoint.fetch('data_width')}),
                  .AXI_ID_WIDTH(#{endpoint.fetch('id_width')}), .AXI_USER_WIDTH(1)) master_core ();
      #{target_logic.join("\n")}

        socgen_#{ir.fetch('config')}_design_top i_dut (
          #{connections.join(",\n      ")}
        );
      #{memory_instances.join("\n")}

        #{driver_module} i_driver (
          .clk_i(#{fabric_clock}), .rst_ni(#{fabric_reset_ni}), .axi(master_core),
          .error_enable_o(memory_error_enable), .error_address_o(memory_error_address),
          .error_mask_o(memory_error_mask), .done_o(driver_done), .pass_o(driver_pass),
          .checked_transactions_o(driver_checks), .b_stall_cycles_o(driver_b_stalls),
          .r_stall_cycles_o(driver_r_stalls)
        );

        initial begin
          void'($value$plusargs("SOCGEN_SEED=%d", simulation_seed));
          wait (#{reset_deasserted});
          for (int unsigned cycle = 0; cycle < #{timeout}; cycle++) begin
            @(posedge #{fabric_clock});
            if (driver_done) begin
              repeat (32) @(posedge #{fabric_clock});
              if (!driver_pass)
                $fatal(1, "SOCGEN_EXTERNAL_AXI_FAIL checks=%0d", driver_checks);
              if (#{outstanding})
                $fatal(1, "SOCGEN_EXTERNAL_AXI_FAIL outstanding transaction after drain");
              $display("SOCGEN_EXTERNAL_AXI_PASS config=#{ir.fetch('config')} seed=%0d cycles=%0d checked=%0d b_stall=%0d r_stall=%0d transactions=%0d error_response=recoverable_bus_error decerr_checks=2 recovery_okay=2",
                       simulation_seed, cycle, driver_checks, driver_b_stalls, driver_r_stalls,
                       #{counters.join(' + ')});
              $finish;
            end
          end
          if (!driver_done)
            $fatal(1, "SOCGEN_EXTERNAL_AXI_FAIL timeout cycles=#{timeout} checked=%0d", driver_checks);
        end
      endmodule
    SV
    top + "\n" + external_axi_driver(
      driver_module, endpoint.fetch('data_width'), endpoint.fetch('id_width'),
      data_region.fetch('start'), probe_address
    )
  end

  def render_config_package(ir, simulation_contract, package_module)
    mailbox = simulation_contract.dig('observers', 'mailbox')
    <<~SV
      // Generated simulation constants only. Checker behavior lives in sim/tb/socgen.
      package #{package_module};
        localparam int unsigned TbNumMasters = #{ir.fetch('masters').length};
        localparam int unsigned TbNumTargets = #{ir.fetch('targets').length};
        localparam int unsigned TbLocalIdWidth = #{ir.dig('fabric', 'local_id_width')};
        localparam int unsigned TbTimeoutCycles = #{simulation_contract.dig('run', 'timeout_cycles')};
        localparam int unsigned TbDefaultSeed = #{simulation_contract.dig('run', 'seed')};
        localparam logic [31:0] TbPassValue = 32'h#{format('%08x', mailbox.fetch('pass_value'))};
        localparam logic [31:0] TbFailValue = 32'h#{format('%08x', mailbox.fetch('fail_value'))};
      endpackage
    SV
  end

  def repository_source(path)
    Pathname.new(path).relative_path_from(Pathname.new(File.expand_path('../../../..', __dir__))).to_s
  end

  def validate_scalar_ports!(ports)
    names = ports.map { |port| port.fetch('name') }
    fail_emit('simulation scalar ports contain duplicates') unless names.uniq.length == names.length
    ports.each do |port|
      next unless port.fetch('direction') == 'input' && port.fetch('required', false)
      fail_emit("required simulation input #{port['name']} lacks default_policy") unless port['default_policy']
    end
  end

  # Simulation wiring only: never feed these connections into the design top.
  # Disabled pins read zero (external pull-down), including per-bit output enables.
  def pin_connection_logic(contract)
    ports = contract.fetch('external_ports').to_h { |port| [port.fetch('name'), port] }
    connections = contract.fetch('pin_connections', [])
    lines = connections.map do |connection|
      value = connection.fetch('from')
      if connection.key?('enable')
        enable = connection.fetch('enable')
        value = ports.fetch(enable).fetch('width') == 1 ? "#{enable} ? #{value} : '0" : "#{value} & #{enable}"
      end
      "  assign #{connection.fetch('to')} = #{value};"
    end
    [connections.map { |connection| connection.fetch('to') }, lines]
  end

  def scalar_port_logic(port, cpu, driven_inputs: [])
    name = port.fetch('name')
    width = port.fetch('width')
    range = width == 1 ? '' : " [#{width - 1}:0]"
    return ["  logic#{range} #{name};"] unless port.fetch('direction') == 'input'
    return ["  logic#{range} #{name};"] if driven_inputs.include?(name)
    case port.fetch('default_policy', 'idle_low')
    when 'idle_low' then ["  logic#{range} #{name} = '0;"]
    when 'idle_high' then ["  logic#{range} #{name} = '1;"]
    when 'clock_100ns' then ["  logic #{name} = 1'b0;", "  always #50 #{name} = ~#{name};"]
    when 'reset_vector'
      ["  logic#{range} #{name} = #{width}'h#{format('%x', cpu.fetch('reset_vector'))};"]
    else fail_emit("unsupported simulation default policy #{port['default_policy']}")
    end
  end

  def domain_connections(domains)
    ordered_domains(domains).flat_map do |_name, domain|
      [".#{domain.fetch('clock_port')}(#{domain.fetch('clock_port')})",
       ".#{domain.fetch('reset_port')}(#{domain.fetch('reset_port')})"]
    end
  end

  def ordered_domains(domains)
    domains.sort_by { |name, _domain| [name == 'fabric' ? 0 : 1, name] }
  end

  def interrupt_widths(providers)
    outputs = providers.values.flat_map { |fragment| fragment.fetch('interrupt_outputs') }
    %w[timer software external].to_h do |role|
      endpoint = outputs.find { |output| output['cpu_role'] == role }
      fail_emit("simulation lacks #{role} interrupt endpoint") unless endpoint
      [role, endpoint.fetch('width')]
    end
  end

  def target_declarations(ir, target, boot_target)
    endpoint = target.fetch('endpoint')
    bytes = endpoint.fetch('data_width') / 8
    region = ir.fetch('regions').select { |entry| entry.fetch('target') == target.fetch('name') }
               .max_by { |entry| entry.fetch('end') - entry.fetch('start') }
    words = [(region.fetch('end') - region.fetch('start')) / bytes, 1].max
    name = target.fetch('name')
    [
      "  AXI_BUS #(.AXI_ADDR_WIDTH(32), .AXI_DATA_WIDTH(#{endpoint.fetch('data_width')}), " \
      ".AXI_ID_WIDTH(#{endpoint.fetch('id_width')}), .AXI_USER_WIDTH(1)) target_#{name} ();",
      "  int unsigned write_bursts_#{name}, read_bursts_#{name}, write_beats_#{name}, read_beats_#{name};",
      "  localparam int unsigned MemoryWords_#{name} = #{words};",
      (name == boot_target ? "  localparam bit IsBoot_#{name} = 1'b1;" : "  localparam bit IsBoot_#{name} = 1'b0;")
    ]
  end

  def memory_instance(_ir, resolution, target, boot_target, controls: false, random_controls: false)
    name = target.fetch('name')
    init = name == boot_target ? '`SOCGEN_PROJECT_FIRMWARE_MEM' : '""'
    domain = resolution.fetch('clock_domains').fetch(target.dig('endpoint', 'clock_domain'))
    clock = domain.fetch('clock_port')
    reset = domain.fetch('reset_active') == 'high' ? "~#{domain.fetch('reset_port')}" : domain.fetch('reset_port')
    error_enable = controls ? 'memory_error_enable' : "1'b0"
    error_address = controls ? 'memory_error_address' : "'0"
    error_mask = controls ? 'memory_error_mask' : "'0"
    random_enable = random_controls ? 'memory_random_wait_enable' : "1'b0"
    random_seed = random_controls ? 'memory_random_wait_seed' : "'0"
    random_mode = random_controls ? 'memory_random_wait_mode' : "'0"
    <<~SV.chomp
      socgen_tb_memory #(
        .MemWords(MemoryWords_#{name}), .InitFile(#{init})
      ) i_memory_#{name} (
        .clk_i(#{clock}), .rst_ni(#{reset}), .axi(target_#{name}),
        .write_burst_count_o(write_bursts_#{name}), .read_burst_count_o(read_bursts_#{name}),
        .write_beat_count_o(write_beats_#{name}), .read_beat_count_o(read_beats_#{name}),
        .error_enable_i(#{error_enable}), .error_address_i(#{error_address}), .error_address_mask_i(#{error_mask}),
        .random_wait_enable_i(#{random_enable}), .random_wait_seed_i(#{random_seed}), .random_wait_mode_i(#{random_mode})
      );
    SV
  end

  def unmapped_probe_address(ir)
    candidate = (1 << ir.dig('fabric', 'address_width')) - 0x1000
    while candidate >= 0
      return candidate unless ir.fetch('regions').any? do |region|
        candidate >= region.fetch('start') && candidate < region.fetch('end')
      end
      candidate -= 0x1000
    end
    fail_emit('external AXI runtime cannot find an unmapped probe address')
  end

  def external_axi_driver(module_name, data_width, id_width, data_base, unmapped_address)
    <<~SV
      module #{module_name} (
        input logic clk_i,
        input logic rst_ni,
        AXI_BUS.Master axi,
        output logic error_enable_o,
        output logic [31:0] error_address_o,
        output logic [31:0] error_mask_o,
        output logic done_o,
        output logic pass_o,
        output int unsigned checked_transactions_o,
        output int unsigned b_stall_cycles_o,
        output int unsigned r_stall_cycles_o
      );
        import axi_pkg::*;
        localparam int unsigned DataWidth = #{data_width};
        localparam int unsigned IdWidth = #{id_width};
        localparam int unsigned StrbWidth = DataWidth / 8;
        localparam logic [2:0] TransferSize = 3'($clog2(StrbWidth));
        localparam logic [31:0] DataBase = 32'h#{format('%08x', data_base)};
        localparam logic [31:0] UnmappedAddress = 32'h#{format('%08x', unmapped_address)};
        localparam logic [DataWidth-1:0] LowerHalfMask = {DataWidth{1'b1}} >> (DataWidth / 2);
        int unsigned errors;

        function automatic logic [DataWidth-1:0] beat_pattern(
          input logic [DataWidth-1:0] base_data,
          input int unsigned beat
        );
          return base_data + DataWidth'(beat);
        endfunction

        task automatic idle_master;
          begin
            axi.aw_id = '0; axi.aw_addr = '0; axi.aw_len = '0; axi.aw_size = TransferSize;
            axi.aw_burst = BURST_INCR; axi.aw_lock = 1'b0; axi.aw_cache = '0; axi.aw_prot = '0;
            axi.aw_qos = '0; axi.aw_region = '0; axi.aw_atop = '0; axi.aw_user = '0; axi.aw_valid = 1'b0;
            axi.w_data = '0; axi.w_strb = '0; axi.w_last = 1'b0; axi.w_user = '0; axi.w_valid = 1'b0;
            axi.b_ready = 1'b0;
            axi.ar_id = '0; axi.ar_addr = '0; axi.ar_len = '0; axi.ar_size = TransferSize;
            axi.ar_burst = BURST_INCR; axi.ar_lock = 1'b0; axi.ar_cache = '0; axi.ar_prot = '0;
            axi.ar_qos = '0; axi.ar_region = '0; axi.ar_user = '0; axi.ar_valid = 1'b0;
            axi.r_ready = 1'b0;
          end
        endtask

        task automatic write_burst(
          input logic [31:0] address,
          input logic [IdWidth-1:0] id,
          input int unsigned beats,
          input logic [DataWidth-1:0] base_data,
          input logic [StrbWidth-1:0] strobe,
          input int unsigned response_stall,
          input logic [1:0] expected_response
        );
          logic [1:0] response;
          logic [IdWidth-1:0] response_id;
          begin
            @(negedge clk_i);
            axi.aw_id = id; axi.aw_addr = address; axi.aw_len = 8'(beats - 1);
            axi.aw_size = TransferSize; axi.aw_burst = BURST_INCR; axi.aw_valid = 1'b1;
            do @(posedge clk_i); while (!axi.aw_ready);
            @(negedge clk_i); axi.aw_valid = 1'b0;
            for (int unsigned beat = 0; beat < beats; beat++) begin
              axi.w_data = beat_pattern(base_data, beat); axi.w_strb = strobe;
              axi.w_last = (beat == beats - 1); axi.w_valid = 1'b1;
              do @(posedge clk_i); while (!axi.w_ready);
              @(negedge clk_i); axi.w_valid = 1'b0;
            end
            repeat (response_stall) begin
              @(posedge clk_i);
              if (axi.b_valid && !axi.b_ready) b_stall_cycles_o++;
            end
            @(negedge clk_i); axi.b_ready = 1'b1;
            do @(posedge clk_i); while (!axi.b_valid);
            response = axi.b_resp; response_id = axi.b_id;
            @(negedge clk_i); axi.b_ready = 1'b0;
            checked_transactions_o++;
            if (response !== expected_response || response_id !== id) begin
              errors++;
              $display("SOCGEN_EXTERNAL_AXI_CHECK_FAIL channel=B addr=%08h id=%0h/%0h resp=%0h/%0h",
                       address, response_id, id, response, expected_response);
            end
          end
        endtask

        task automatic read_burst(
          input logic [31:0] address,
          input logic [IdWidth-1:0] id,
          input int unsigned beats,
          input logic [DataWidth-1:0] expected_base,
          input int unsigned response_stall,
          input logic [1:0] expected_response,
          input logic check_data
        );
          logic [DataWidth-1:0] data;
          logic [1:0] response;
          logic [IdWidth-1:0] response_id;
          logic last;
          begin
            @(negedge clk_i);
            axi.ar_id = id; axi.ar_addr = address; axi.ar_len = 8'(beats - 1);
            axi.ar_size = TransferSize; axi.ar_burst = BURST_INCR; axi.ar_valid = 1'b1;
            do @(posedge clk_i); while (!axi.ar_ready);
            @(negedge clk_i); axi.ar_valid = 1'b0;
            for (int unsigned beat = 0; beat < beats; beat++) begin
              repeat (response_stall) begin
                @(posedge clk_i);
                if (axi.r_valid && !axi.r_ready) r_stall_cycles_o++;
              end
              @(negedge clk_i); axi.r_ready = 1'b1;
              do @(posedge clk_i); while (!axi.r_valid);
              data = axi.r_data; response = axi.r_resp; response_id = axi.r_id; last = axi.r_last;
              @(negedge clk_i); axi.r_ready = 1'b0;
              if (response !== expected_response || response_id !== id || last !== (beat == beats - 1) ||
                  (check_data && data !== beat_pattern(expected_base, beat))) begin
                errors++;
                $display("SOCGEN_EXTERNAL_AXI_CHECK_FAIL channel=R addr=%08h beat=%0d id=%0h/%0h resp=%0h/%0h last=%0b data=%h expected=%h",
                         address, beat, response_id, id, response, expected_response, last,
                         data, beat_pattern(expected_base, beat));
              end
            end
            checked_transactions_o++;
          end
        endtask

        initial begin
          logic [DataWidth-1:0] original_data;
          logic [DataWidth-1:0] replacement_data;
          logic [DataWidth-1:0] partial_expected;
          logic [StrbWidth-1:0] partial_strobe;
          errors = 0; done_o = 1'b0; checked_transactions_o = 0;
          b_stall_cycles_o = 0; r_stall_cycles_o = 0;
          error_enable_o = 1'b0; error_address_o = '0; error_mask_o = 32'hffff_ffff;
          idle_master();
          wait (rst_ni === 1'b1);
          repeat (4) @(posedge clk_i);

          for (int unsigned length_index = 0; length_index < 4; length_index++) begin
            int unsigned beats;
            logic [31:0] address;
            logic [DataWidth-1:0] data;
            beats = 1 << length_index;
            address = DataBase + 32'h100 + length_index * 32'h80;
            data = DataWidth'(64'h1000_0000_0000_0000 + length_index * 64'h100);
            write_burst(address, IdWidth'(length_index + 1), beats, data, '1, 0, RESP_OKAY);
            read_burst(address, IdWidth'(length_index + 9), beats, data, 0, RESP_OKAY, 1'b1);
          end

          original_data = DataWidth'(64'h1122_3344_5566_7788);
          replacement_data = DataWidth'(64'haabb_ccdd_eeff_0011);
          partial_strobe = {StrbWidth{1'b1}} >> (StrbWidth / 2);
          partial_expected = (original_data & ~LowerHalfMask) | (replacement_data & LowerHalfMask);
          write_burst(DataBase + 32'h400, IdWidth'(17), 1, original_data, '1, 0, RESP_OKAY);
          write_burst(DataBase + 32'h400, IdWidth'(18), 1, replacement_data, '0, 0, RESP_OKAY);
          read_burst(DataBase + 32'h400, IdWidth'(19), 1, original_data, 0, RESP_OKAY, 1'b1);
          write_burst(DataBase + 32'h400, IdWidth'(20), 1, replacement_data, partial_strobe, 0, RESP_OKAY);
          read_burst(DataBase + 32'h400, IdWidth'(21), 1, partial_expected, 0, RESP_OKAY, 1'b1);

          write_burst(DataBase + 32'h500, IdWidth'(22), 1, DataWidth'(64'h5000), '1, 0, RESP_OKAY);
          read_burst(DataBase + 32'h500, IdWidth'(23), 1, DataWidth'(64'h5000), 0, RESP_OKAY, 1'b1);
          write_burst(DataBase + 32'h508, IdWidth'(24), 1, DataWidth'(64'h5008), '1, 1, RESP_OKAY);
          read_burst(DataBase + 32'h508, IdWidth'(25), 1, DataWidth'(64'h5008), 1, RESP_OKAY, 1'b1);
          write_burst(DataBase + 32'h510, IdWidth'(26), 1, DataWidth'(64'h5010), '1, 7, RESP_OKAY);
          read_burst(DataBase + 32'h510, IdWidth'(27), 1, DataWidth'(64'h5010), 7, RESP_OKAY, 1'b1);
          write_burst(DataBase + 32'h518, IdWidth'(28), 1, DataWidth'(64'h5018), '1, 32, RESP_OKAY);
          read_burst(DataBase + 32'h518, IdWidth'(29), 1, DataWidth'(64'h5018), 32, RESP_OKAY, 1'b1);

          write_burst(DataBase + 32'h600, IdWidth'(10), 1, DataWidth'(64'h6000), '1, 0, RESP_OKAY);
          fork
            write_burst(DataBase + 32'h608, IdWidth'(11), 2, DataWidth'(64'h6100), '1, 7, RESP_OKAY);
            read_burst(DataBase + 32'h600, IdWidth'(30), 1, DataWidth'(64'h6000), 7, RESP_OKAY, 1'b1);
          join

          error_address_o = DataBase + 32'h700; error_enable_o = 1'b1;
          repeat (2) @(posedge clk_i);
          write_burst(DataBase + 32'h700, IdWidth'(12), 1, DataWidth'(64'h7000), '1, 0, RESP_SLVERR);
          read_burst(DataBase + 32'h700, IdWidth'(13), 1, '0, 0, RESP_SLVERR, 1'b0);
          error_enable_o = 1'b0;
          write_burst(DataBase + 32'h708, IdWidth'(14), 1, DataWidth'(64'h7008), '1, 0, RESP_OKAY);
          read_burst(DataBase + 32'h708, IdWidth'(15), 1, DataWidth'(64'h7008), 0, RESP_OKAY, 1'b1);

          write_burst(UnmappedAddress, IdWidth'(16), 1, DataWidth'(64'hdead), '1, 0, RESP_DECERR);
          read_burst(UnmappedAddress, IdWidth'(31), 1, '0, 0, RESP_DECERR, 1'b0);
          write_burst(DataBase + 32'h780, IdWidth'(6), 1, DataWidth'(64'h7800), '1, 0, RESP_OKAY);
          read_burst(DataBase + 32'h780, IdWidth'(7), 1, DataWidth'(64'h7800), 0, RESP_OKAY, 1'b1);

          // RVALID/BVALID may arrive one cycle after the programmed 32-cycle
          // READY suppression begins, so at least 31 response-stall cycles
          // must be directly observable on each response channel.
          if (b_stall_cycles_o < 31 || r_stall_cycles_o < 31) begin
            errors++;
            $display("SOCGEN_EXTERNAL_AXI_CHECK_FAIL insufficient backpressure b=%0d r=%0d",
                     b_stall_cycles_o, r_stall_cycles_o);
          end
          done_o = 1'b1;
        end

        always_comb pass_o = done_o && (errors == 0);
      endmodule
    SV
  end

  def mailbox_contract(ir, simulation_contract)
    contract = simulation_contract.dig('observers', 'mailbox')
    target = ir.fetch('targets').find { |entry| entry.fetch('name') == contract.fetch('target') }
    fail_emit("mailbox target #{contract['target']} is absent from resolved IR") unless target
    bytes = target.dig('endpoint', 'data_width') / 8
    offset = contract.fetch('offset')
    fail_emit('mailbox diagnostic words require at least 12 preceding bytes') if offset < 12
    expressions = {
      'expression' => memory_word_expression(target.fetch('name'), bytes, offset),
      'stage_expression' => memory_word_expression(target.fetch('name'), bytes, contract.fetch('stage_offset')),
      'expected_expression' => memory_word_expression(target.fetch('name'), bytes, contract.fetch('expected_offset')),
      'got_expression' => memory_word_expression(target.fetch('name'), bytes, contract.fetch('got_offset'))
    }
    region = ir.fetch('regions').find do |entry|
      entry.fetch('target') == target.fetch('name') &&
        contract.fetch('offset') < entry.fetch('end') - entry.fetch('start')
    end
    fail_emit("mailbox target #{target['name']} lacks a region covering offset #{contract['offset']}") unless region
    expressions.merge('pass_value' => contract.fetch('pass_value'),
                      'fail_value' => contract.fetch('fail_value'),
                      'address' => region.fetch('start') + contract.fetch('offset'))
  end

  def clock_reset_logic(simulation_contract)
    clocks = simulation_contract.fetch('clocks')
    resets = simulation_contract.fetch('resets')
    release_cycles = resets.map { |reset| reset.fetch('release_after_reference_cycles') }.uniq
    fail_emit('all resets must currently share one release cycle') unless release_cycles.length == 1
    reference_domain = simulation_contract.dig('run', 'reference_clock_domain')
    reference_clock = clocks.find { |clock| clock.fetch('domain') == reference_domain }
    fail_emit("reference clock domain #{reference_domain} is absent") unless reference_clock

    lines = clocks.each_with_index.flat_map do |clock, index|
      domain = clock.fetch('domain')
      port = clock.fetch('port')
      [
        "  logic #{port};",
        "  socgen_tb_clock #(.ClockIndex(#{index}), .PeriodNs(#{clock.fetch('period_ns')}), " \
        ".PhaseNs(#{clock.fetch('phase_ns')})) " \
        "i_clock_#{domain} (.clk_o(#{port}));"
      ]
    end
    active_high_mask = resets.each_with_index.sum do |reset, index|
      reset.fetch('active') == 'high' ? (1 << index) : 0
    end
    lines << "  logic [#{resets.length - 1}:0] socgen_reset_bus;"
    lines << '  logic socgen_runtime_reset_requested;'
    lines << '  logic socgen_runtime_reset_active;'
    lines << '  logic socgen_runtime_reset_done;'
    lines << '  logic [5:1] socgen_runtime_reset_triggers;'
    resets.each_with_index do |reset, index|
      lines << "  logic #{reset.fetch('port')};"
      lines << "  assign #{reset.fetch('port')} = socgen_reset_bus[#{index}];"
    end
    lines << "  socgen_tb_reset_sequencer #(.NumResets(#{resets.length}), " \
             ".ReleaseCycles(#{release_cycles.first}), " \
             ".ActiveHighMask(#{resets.length}'h#{active_high_mask.to_s(16)})) i_reset_sequencer " \
             "(.ref_clk_i(#{reference_clock.fetch('port')}), " \
             ".runtime_reset_triggers_i(socgen_runtime_reset_triggers), .reset_o(socgen_reset_bus), " \
             ".runtime_reset_requested_o(socgen_runtime_reset_requested), " \
             ".runtime_reset_active_o(socgen_runtime_reset_active), " \
             ".runtime_reset_done_o(socgen_runtime_reset_done));"
    deasserted = resets.map do |reset|
      reset.fetch('active') == 'high' ? "!#{reset.fetch('port')}" : reset.fetch('port')
    end.join(' && ')
    [lines, deasserted]
  end

  def runtime_reset_trigger_logic(resolution, external_targets)
    target_signals = external_targets.map { |target| "target_#{target.fetch('name')}" }
    write_split = target_signals.map do |signal|
      "((#{signal}.aw_valid && #{signal}.aw_ready) && " \
        "!(#{signal}.w_valid && #{signal}.w_ready))"
    end
    b_response = target_signals.map { |signal| "#{signal}.b_valid" }
    r_response = target_signals.map { |signal| "#{signal}.r_valid" }
    apb_instances = resolution.fetch('instances').select do |instance|
      instance.fetch('protocol') == 'apb4' && instance['island'] && instance.key?('local_index')
    end.sort_by { |instance| [instance.fetch('island'), instance.fetch('local_index')] }
    apb_wait = apb_instances.map do |instance|
      signal = "i_dut.i_provider.provider_#{instance.fetch('island')}[#{instance.fetch('local_index')}]"
      "(#{signal}.psel && #{signal}.penable && !#{signal}.pready)"
    end
    lines = [
      '  assign socgen_runtime_reset_triggers[1] = fabric_idle;',
      "  assign socgen_runtime_reset_triggers[2] = #{write_split.empty? ? "1'b0" : write_split.join(' || ')};",
      "  assign socgen_runtime_reset_triggers[3] = #{b_response.empty? ? "1'b0" : b_response.join(' || ')};",
      "  assign socgen_runtime_reset_triggers[4] = #{r_response.empty? ? "1'b0" : r_response.join(' || ')};",
      "  assign socgen_runtime_reset_triggers[5] = #{apb_wait.empty? ? "1'b0" : apb_wait.join(' || ')};"
    ]
    unless apb_instances.empty?
      instance = apb_instances.first
      signal = "i_dut.i_provider.provider_#{instance.fetch('island')}[#{instance.fetch('local_index')}]"
      clock_domain = instance.fetch('clock_domain')
      clock = resolution.fetch('clock_domains').fetch(clock_domain).fetch('clock_port')
      lines.concat([
        '  int unsigned socgen_apb_wait_cycles = 0;',
        '  initial begin : socgen_apb_wait_injector',
        '    void\'($value$plusargs("SOCGEN_APB_WAIT_CYCLES=%d", socgen_apb_wait_cycles));',
        '    if (socgen_apb_wait_cycles > 256)',
        '      $fatal(1, "SOCGEN_APB_WAIT_CYCLES must be 0..256 cycles=%0d", socgen_apb_wait_cycles);',
        '    if (socgen_apb_wait_cycles != 0) begin',
        "      wait (#{signal}.psel && !#{signal}.penable);",
        "      force #{signal}.pready = 1'b0;",
        '      $display("SOCGEN_APB_WAIT_ASSERT cycles=%0d", socgen_apb_wait_cycles);',
        "      repeat (socgen_apb_wait_cycles) @(posedge #{clock});",
        "      release #{signal}.pready;",
        '      $display("SOCGEN_APB_WAIT_RELEASE cycles=%0d", socgen_apb_wait_cycles);',
        '    end',
        '  end'
      ])
    end
    lines
  end

  def memory_word_expression(target_name, bytes, offset)
    word = offset / bytes
    lane = offset % bytes
    fail_emit("mailbox diagnostic at offset #{offset} crosses a memory word") if lane + 4 > bytes
    "i_memory_#{target_name}.i_memory.memory[#{word}][#{lane * 8} +: 32]"
  end

  def fail_emit(message)
    raise Error, message
  end
end
