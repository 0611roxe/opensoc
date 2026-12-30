# frozen_string_literal: true

require_relative '../diagnostics'

# Conservative structural capacity model. It intentionally avoids cycle-exact
# claims and reports only limits derivable from the resolved topology.
module SocgenFabricBudget
  SCHEMA = 1
  module_function

  def build(ir)
    masters = ir.fetch('masters').sort_by { |entry| entry.fetch('index') }
    targets = ir.fetch('targets').sort_by { |entry| entry.fetch('index') }
    source_bits = [masters.length - 1, 0].max.bit_length
    local_width = ir.dig('fabric', 'local_id_width')
    required_width = local_width + source_bits
    actual_width = ir.dig('fabric', 'target_id_width')
    fail_budget("fabric target ID width #{actual_width} cannot preserve #{required_width} bits") if
      actual_width < required_width

    warnings = []
    master_rows = masters.map do |master|
      performance = master.fetch('performance')
      requested = [performance.fetch('max_read_outstanding'),
                   performance.fetch('max_write_outstanding')].max
      capability = master.dig('plan', 'capabilities', 'max_outstanding') || requested
      fail_budget("master #{master['name']} requests zero outstanding") unless requested.positive?
      if requested > capability
        if master.dig('plan', 'capabilities', 'enforce_requested_outstanding')
          fail_budget("master #{master['name']} requests #{requested} outstanding above capability #{capability}")
        end
        warnings << {
          'code' => 'SOCGEN-W430', 'path' => "master:#{master.fetch('name')}",
          'message' => "configured capacity #{requested} exceeds provider issue limit #{capability}"
        }
      end
      {
        'name' => master.fetch('name'), 'index' => master.fetch('index'),
        'protocol' => master.dig('endpoint', 'protocol'), 'requested_outstanding' => requested,
        'effective_outstanding' => [requested, capability].min,
        'capability_limit' => capability, 'adapter_chain' => master.fetch('adapter_chain')
      }
    end
    by_master = master_rows.to_h { |entry| [entry.fetch('name'), entry] }
    target_rows = targets.map do |target|
      paths = ir.fetch('paths').select { |path| path.fetch('target') == target.fetch('name') }
      request = paths.map { |path| by_master.fetch(path.fetch('master')).fetch('effective_outstanding') }.max || 1
      performance = target.fetch('performance')
      adapters = target.fetch('adapter_chain')
      protocol = target.dig('endpoint', 'protocol')
      capability = target.dig('plan', 'capabilities', 'max_outstanding') || request
      configured_limit = performance.fetch('max_outstanding', capability)
      fail_budget("target #{target['name']} configures zero outstanding") unless configured_limit.positive?
      if configured_limit > capability
        if target.dig('plan', 'capabilities', 'enforce_configured_outstanding')
          fail_budget("target #{target['name']} configures #{configured_limit} outstanding above capability #{capability}")
        end
        warnings << {
          'code' => 'SOCGEN-W432', 'path' => "target:#{target.fetch('name')}",
          'message' => "configured capacity #{configured_limit} exceeds provider accept limit #{capability}"
        }
      end
      serialization = %w[apb3 apb4 ahb_lite].include?(protocol) ||
                      adapters.any? { |name| name.match?(/to_(?:apb[34]|ahb_lite)/) }
      if serialization && target.dig('plan', 'capabilities', 'requires_parallel_outstanding')
        fail_budget("target #{target['name']} requires parallel outstanding behind a serializing bridge")
      end
      path_limit = [capability, configured_limit, (serialization ? 1 : configured_limit)].min
      cdc = adapters.any? { |name| name.include?('cdc') }
      cdc_depth = cdc ? (1 << performance.fetch('cdc_log_depth')) : nil
      min_cdc_depth = target.dig('plan', 'capabilities', 'min_cdc_fifo_depth') || 1
      if cdc && cdc_depth < min_cdc_depth
        fail_budget("target #{target['name']} CDC FIFO depth #{cdc_depth} is below provider minimum #{min_cdc_depth}")
      end
      path_limit = [path_limit, cdc_depth].min if cdc_depth
      if request > path_limit
        warnings << {
          'code' => 'SOCGEN-W431', 'path' => "target:#{target.fetch('name')}",
          'message' => "requested outstanding #{request} exceeds structural path limit #{path_limit}"
        }
      end
      burst_split = adapters.any? { |name| name.include?('burst_splitter') }
      width_adapter = adapters.find { |name| name.include?('width_') }
      slices = performance.fetch('register_slices', 0) + performance.fetch('post_limiter_register_slices', 0) +
               performance.fetch('b_response_slices', 0)
      penalty = slices + (cdc ? (2 * performance.fetch('cdc_sync_stages') + 1) : 0) +
                (serialization ? 2 : 0)
      {
        'name' => target.fetch('name'), 'index' => target.fetch('index'), 'protocol' => protocol,
        'adapter_chain' => adapters, 'requested_outstanding' => request, 'path_limit' => path_limit,
        'cdc' => {
          'enabled' => cdc, 'command_fifo_depth' => cdc_depth,
          'response_fifo_depth' => cdc_depth,
          'estimated_penalty_cycles' => cdc ? 2 * performance.fetch('cdc_sync_stages') + 1 : 0
        },
        'bridge' => {
          'serialization' => serialization ? 'single_outstanding' : 'none',
          'max_burst_expansion' => burst_split ? 256 : 1,
          'width_conversion' => width_adapter || 'none'
        },
        'register_slices' => slices, 'estimated_min_latency_cycles' => penalty,
        'latency_budget_cycles' => performance.fetch('latency_budget_cycles', nil)
      }
    end
    deep_freeze(
      'schema' => SCHEMA, 'config' => ir.fetch('config'),
      'id' => {
        'local_width' => local_width, 'source_bits' => source_bits,
        'target_width_required' => required_width, 'target_width_actual' => actual_width
      },
      'masters' => master_rows, 'targets' => target_rows,
      'warnings' => warnings.sort_by { |entry| [entry.fetch('code'), entry.fetch('path')] }
    )
  rescue KeyError => error
    fail_budget("resolved IR lacks budget field #{error.key}")
  end

  def render_markdown(report)
    lines = ["# Fabric Budget: #{report.fetch('config')}", '',
             '| Item | Value |', '|---|---:|',
             "| Local ID width | #{report.dig('id', 'local_width')} |",
             "| Source bits | #{report.dig('id', 'source_bits')} |",
             "| Required target ID width | #{report.dig('id', 'target_width_required')} |",
             "| Actual target ID width | #{report.dig('id', 'target_width_actual')} |", '',
             '| Target | Protocol | Requested | Limit | CDC depth | Serialization | Penalty |',
             '|---|---|---:|---:|---:|---|---:|']
    report.fetch('targets').each do |target|
      depth = target.dig('cdc', 'command_fifo_depth') || '-'
      lines << "| #{target['name']} | #{target['protocol']} | #{target['requested_outstanding']} | " \
               "#{target['path_limit']} | #{depth} | #{target.dig('bridge', 'serialization')} | " \
               "#{target['estimated_min_latency_cycles']} |"
    end
    lines << ''
    lines << "Warnings: #{report.fetch('warnings').length}"
    report.fetch('warnings').each do |warning|
      lines << "- `#{warning['code']}` #{warning['path']}: #{warning['message']}"
    end
    lines.join("\n") + "\n"
  end

  def deep_freeze(value)
    case value
    when Hash then value.each { |key, child| deep_freeze(key); deep_freeze(child) }
    when Array then value.each { |child| deep_freeze(child) }
    end
    value.freeze
  end

  def fail_budget(message)
    raise SocgenDiagnostics::Error.new(
      message, code: 'SOCGEN-E431', context: 'fabric capacity budget',
      hint: 'increase ID/FIFO capacity, lower outstanding, or select a less serializing path'
    )
  end
end
