#!/usr/bin/env ruby
# frozen_string_literal: true

require_relative '../../lib/planning/performance_planner'

base = {
  'fabric' => { 'performance' => { 'ingress_cdc_log_depth' => 3,
                                  'ingress_cdc_sync_stages' => 3,
                                  'max_master_transactions' => 16 } },
  'masters' => [
    { 'name' => 'cpu', 'protocol' => 'axi4', 'performance' => { 'max_read_outstanding' => 8 },
      'qos' => { 'priority' => 0 } },
    { 'name' => 'dma', 'protocol' => 'ahb_lite',
      'performance' => { 'posted_write_enable' => true, 'posted_write_depth' => 4 },
      'qos' => { 'priority' => 2 } }
  ],
  'targets' => {
    'mem' => { 'protocol' => 'axi4', 'transaction' => { 'max_outstanding' => 8 },
               'performance' => { 'queue_depth' => 4, 'b_response_slices' => 1,
                                  'post_limiter_register_slices' => 2 },
               'qos' => { 'grant_quantum' => 8, 'aging_thresholds' => [16, 32, 64] } },
    'regs' => { 'protocol' => 'apb4' }
  },
  'features' => { 'qos' => { 'enabled' => true, 'levels' => 4, 'aging_cycles' => 128,
                              'runtime_config' => true } }
}
plan = SocgenPerformancePlanner.plan(base)
abort 'fabric performance override lost' unless plan.dig('fabric', 'ingress_cdc_log_depth') == 3
abort 'fabric CDC synchronizer override lost' unless plan.dig('fabric', 'ingress_cdc_sync_stages') == 3
abort 'AHB posted depth lost' unless plan.dig('masters', 'dma', 'posted_write_depth') == 4
abort 'target queue lost' unless plan.dig('targets', 'mem', 'queue_depth') == 4
abort 'target B-response slice lost' unless plan.dig('targets', 'mem', 'b_response_slices') == 1
abort 'target post-limiter slices lost' unless
  plan.dig('targets', 'mem', 'post_limiter_register_slices') == 2
abort 'QoS priority lost' unless plan.dig('qos', 'masters', 'dma', 'priority') == 2
abort 'QoS target policy lost' unless plan.dig('qos', 'targets', 'mem') == {
  'enabled' => true, 'grant_quantum' => 8, 'aging_thresholds' => [16, 32, 64], 'max_promotions' => 3
}

negative_cases = {
  'cdc_depth' => lambda { |value| value['fabric']['performance']['ingress_cdc_log_depth'] = 5 },
  'queue_depth' => lambda { |value| value['targets']['mem']['performance']['queue_depth'] = 3 },
  'b_response_slices' => lambda do |value|
    value['targets']['mem']['performance']['b_response_slices'] = 3
  end,
  'post_limiter_register_slices' => lambda do |value|
    value['targets']['mem']['performance']['post_limiter_register_slices'] = 3
  end,
  'apb_outstanding' => lambda { |value| value['targets']['regs']['performance'] = { 'max_outstanding' => 2 } },
  'posted_protocol' => lambda do |value|
    value['masters'][0]['performance']['posted_write_enable'] = true
  end,
  'priority' => lambda { |value| value['masters'][0]['qos']['priority'] = 4 },
  'sync_stages' => lambda { |value| value['masters'][0]['performance']['cdc_sync_stages'] = 1 },
  'apb_sync_stages' => lambda do |value|
    value['targets']['regs']['performance'] = { 'cdc_sync_stages' => 3 }
  end,
  'aging_thresholds' => lambda do |value|
    value['targets']['mem']['qos']['aging_thresholds'] = [1, 2]
  end
}
negative_cases.each do |label, mutation|
  invalid = Marshal.load(Marshal.dump(base))
  mutation.call(invalid)
  begin
    SocgenPerformancePlanner.plan(invalid)
    abort "performance negative #{label} unexpectedly passed"
  rescue SocgenPerformancePlanner::Error
    nil
  end
end

puts "SOCGEN_PERFORMANCE_PLANNER_PASS static=1 qos=1 negatives=#{negative_cases.length}"
