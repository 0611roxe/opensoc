#!/usr/bin/env ruby
# frozen_string_literal: true

require_relative '../../lib/planning/fabric_budget'

def endpoint(protocol, index, id_width)
  { 'index' => index, 'protocol' => protocol, 'data_width' => 32,
    'id_width' => id_width, 'clock_domain' => protocol == 'axi4' ? 'fabric' : 'peripheral' }
end

def budget_ir(master_count:, requested:, cdc_depth:)
  source_bits = [master_count - 1, 0].max.bit_length
  target_id = 5 + source_bits
  masters = master_count.times.map do |index|
    {
      'name' => "m#{index}", 'index' => index, 'endpoint' => endpoint('axi4', index, 5),
      'adapter_chain' => ['direct'],
      'plan' => { 'capabilities' => { 'max_outstanding' => 16 } },
      'performance' => { 'max_read_outstanding' => requested, 'max_write_outstanding' => requested }
    }
  end
  specs = [
    ['apb3', 'apb3', %w[axi_burst_splitter axi_to_axi_lite axi_lite_to_apb3_cdc]],
    ['apb4', 'apb4', %w[axi_burst_splitter axi_to_axi_lite axi_lite_to_apb4_cdc]],
    ['ahb', 'ahb_lite', %w[axi_burst_limiter axi_to_ahb_lite]],
    ['axi_cdc', 'axi4', %w[axi_target_cdc]],
    ['axi_width', 'axi4', %w[axi_width_downsizer_64_to_32]]
  ]
  targets = specs.each_with_index.map do |(name, protocol, adapters), index|
    {
      'name' => name, 'index' => index, 'endpoint' => endpoint(protocol, index, target_id),
      'adapter_chain' => adapters,
      'plan' => { 'capabilities' => { 'max_outstanding' => 16 } },
      'performance' => {
        'max_outstanding' => 16, 'cdc_log_depth' => cdc_depth.bit_length - 1,
        'cdc_sync_stages' => 2, 'register_slices' => 0,
        'post_limiter_register_slices' => 0, 'b_response_slices' => 0,
        'latency_budget_cycles' => 64
      }
    }
  end
  paths = masters.flat_map do |master|
    targets.map do |target|
      { 'master' => master.fetch('name'), 'target' => target.fetch('name') }
    end
  end
  {
    'config' => "budget_#{master_count}_#{requested}_#{cdc_depth}",
    'fabric' => { 'local_id_width' => 5, 'target_id_width' => target_id },
    'masters' => masters, 'targets' => targets, 'paths' => paths
  }
end

matrix = 0
[1, 2, 3].each do |masters|
  [1, 2, 4, 8, 16].each do |outstanding|
    [1, 2, 4, 8].each do |depth|
      report = SocgenFabricBudget.build(
        budget_ir(master_count: masters, requested: outstanding, cdc_depth: depth)
      )
      matrix += 1
      abort 'budget report is not deeply frozen' unless report.frozen? && report['targets'].frozen?
      abort 'ID source-bit accounting mismatch' unless
        report.dig('id', 'source_bits') == [masters - 1, 0].max.bit_length
      by_name = report.fetch('targets').to_h { |entry| [entry.fetch('name'), entry] }
      abort 'APB3/APB4/AHB serialization was not modeled' unless
        %w[apb3 apb4 ahb].all? { |name| by_name.dig(name, 'bridge', 'serialization') == 'single_outstanding' }
      abort 'burst expansion was not modeled' unless
        by_name.dig('apb3', 'bridge', 'max_burst_expansion') == 256 &&
        by_name.dig('apb4', 'bridge', 'max_burst_expansion') == 256
      abort 'CDC depth/penalty mismatch' unless
        by_name.dig('axi_cdc', 'cdc', 'command_fifo_depth') == depth &&
        by_name.dig('axi_cdc', 'cdc', 'estimated_penalty_cycles') == 5
      abort '32/64 width conversion was not reported' unless
        by_name.dig('axi_width', 'bridge', 'width_conversion') == 'axi_width_downsizer_64_to_32'
      expected_cdc_warning = outstanding > depth
      actual_cdc_warning = report.fetch('warnings').any? { |warning| warning['path'] == 'target:axi_cdc' }
      abort 'CDC outstanding warning boundary mismatch' unless actual_cdc_warning == expected_cdc_warning
      markdown = SocgenFabricBudget.render_markdown(report)
      abort 'budget Markdown omitted target data' unless markdown.include?('| axi_cdc |')
    end
  end
end

bad = budget_ir(master_count: 3, requested: 1, cdc_depth: 4)
bad['fabric']['target_id_width'] = 5
negatives = {
  'undersized target ID' => bad,
  'master capability' => budget_ir(master_count: 1, requested: 4, cdc_depth: 4).tap do |ir|
    ir['masters'][0]['plan']['capabilities']['max_outstanding'] = 2
    ir['masters'][0]['plan']['capabilities']['enforce_requested_outstanding'] = true
  end,
  'target capability' => budget_ir(master_count: 1, requested: 1, cdc_depth: 4).tap do |ir|
    target = ir['targets'].find { |entry| entry['name'] == 'axi_cdc' }
    target['plan']['capabilities']['max_outstanding'] = 8
    target['plan']['capabilities']['enforce_configured_outstanding'] = true
    target['performance']['max_outstanding'] = 16
  end,
  'CDC provider minimum' => budget_ir(master_count: 1, requested: 1, cdc_depth: 2).tap do |ir|
    target = ir['targets'].find { |entry| entry['name'] == 'axi_cdc' }
    target['plan']['capabilities']['min_cdc_fifo_depth'] = 4
  end,
  'serial bridge parallel requirement' => budget_ir(master_count: 1, requested: 1, cdc_depth: 4).tap do |ir|
    target = ir['targets'].find { |entry| entry['name'] == 'apb4' }
    target['plan']['capabilities']['requires_parallel_outstanding'] = true
  end
}
negatives.each do |label, invalid|
  begin
    SocgenFabricBudget.build(invalid)
    abort "#{label} unexpectedly passed"
  rescue SocgenDiagnostics::Error => error
    abort "#{label} diagnostic mismatch: #{error.formatted}" unless error.code == 'SOCGEN-E431'
  end
end

puts "SOCGEN_FABRIC_BUDGET_PASS matrix=#{matrix} masters=1,2,3 outstanding=1,2,4,8,16 " \
     "cdc=1,2,4,8 protocols=APB3,APB4,AHB,AXI width=32/64 negatives=#{negatives.length}"
