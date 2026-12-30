# frozen_string_literal: true

require 'csv'

module SocgenReportEmitter
  module_function

  def emit(resolved_ir)
    {
      'address_map.csv' => address_map(resolved_ir),
      'connectivity.csv' => connectivity(resolved_ir),
      'performance_contract.csv' => performance_contract(resolved_ir)
    }.freeze
  end

  def address_map(ir)
    CSV.generate do |csv|
      csv << %w[index name target start end access]
      ir.fetch('regions').each do |region|
        csv << [region.fetch('index'), region.fetch('name'), region.fetch('target'),
                format('0x%08x', region.fetch('start')), format('0x%08x', region.fetch('end')),
                region.fetch('access').join('|')]
      end
    end
  end

  def connectivity(ir)
    CSV.generate do |csv|
      csv << %w[master region target bridge_chain cdc_present cdc_required]
      ir.fetch('paths').each do |path|
        csv << [path.fetch('master'), path.fetch('region'), path.fetch('target'),
                path.fetch('bridges').join('|'), path.fetch('cdc') ? 1 : 0,
                path.fetch('cdc_required') ? 1 : 0]
      end
    end
  end

  RTL_MAPPINGS = {
    'fabric.ingress_cdc_log_depth' => 'ocn_multiclock_xbar.CdcLogDepth',
    'fabric.target_cdc_log_depth' => 'target_chain.axi_target_cdc.LogDepth',
    'fabric.ingress_cdc_sync_stages' => 'ocn_multiclock_xbar.CdcSyncStages',
    'fabric.target_cdc_sync_stages' => 'target_chain.axi_target_cdc.SyncStages',
    'fabric.max_master_transactions' => 'ocn_multiclock_xbar.MaxMasterTransactions',
    'fabric.max_target_transactions' => 'ocn_multiclock_xbar.MaxTargetTransactions',
    'fabric.target_queue_depth' => 'target_chain.axi_transaction_fifo.Depth',
    'fabric.register_slices' => 'typed_chain.axi_register_slice.count',
    'master.cdc_log_depth' => 'master_chain.axi_ingress_cdc.LogDepth',
    'master.cdc_sync_stages' => 'master_chain.axi_ingress_cdc.SyncStages',
    'master.posted_write_enable' => 'master_chain.ahb_lite_to_axi32.PostedWriteEnable',
    'master.write_sanitizer_enable' => 'master_chain.ocn_axi_write_sanitizer',
    'master.posted_write_depth' => 'master_chain.ahb_lite_to_axi32.PostedCommandDepth',
    'master.max_read_outstanding' => 'planner.capacity.max_read_outstanding',
    'master.max_write_outstanding' => 'planner.capacity.max_write_outstanding',
    'master.register_slices' => 'master_chain.axi_register_slice.count',
    'target.cdc_log_depth' => 'target_chain.axi_target_cdc.LogDepth',
    'target.cdc_sync_stages' => 'target_chain.axi_target_cdc.SyncStages_or_APB_fixed_2',
    'target.queue_depth' => 'target_chain.axi_transaction_fifo.Depth',
    'target.max_outstanding' => 'planner.capacity.max_outstanding',
    'target.register_slices' => 'target_chain.axi_register_slice.count',
    'target.post_limiter_register_slices' => 'target_chain.post_limiter_axi_register_slice.count',
    'target.b_response_slices' => 'target_chain.axi_b_response_slice.count',
    'target.latency_budget_cycles' => 'planner.constraint.latency_budget_cycles',
    'qos.enabled' => 'ocn_cfg_multiclock_xbar.EnableQos',
    'qos.policy' => 'qos_arbitration.policy',
    'qos.levels' => 'qos_arbitration.levels',
    'qos.aging_cycles' => 'qos_arbitration.aging_cycles',
    'qos.runtime_config' => 'ocn_cfg_registers.capability.qos_runtime',
    'qos_master.priority' => 'qos_source_cfg.priority',
    'qos_master.admission_enable' => 'qos_source_cfg.admission_enable',
    'qos_target.enabled' => 'qos_target_cfg.enable',
    'qos_target.grant_quantum' => 'qos_target_cfg.grant_quantum',
    'qos_target.aging_thresholds' => 'qos_aging_cfg.thresholds',
    'qos_target.max_promotions' => 'qos_aging_cfg.max_promotions'
  }.freeze

  def performance_contract(ir)
    performance = ir.fetch('performance', {})
    mappings = ir.fetch('backend') == 'topology_only' ? {} : RTL_MAPPINGS
    CSV.generate do |csv|
      csv << %w[scope name field value resolved_ir_path rtl_mapping]
      append_performance_rows(csv, mappings, 'fabric', 'fabric', performance.fetch('fabric', {}),
                              'performance.fabric', 'fabric')
      performance.fetch('masters', {}).sort.each do |name, fields|
        append_performance_rows(csv, mappings, 'master', name, fields,
                                "performance.masters.#{name}", 'master')
      end
      performance.fetch('targets', {}).sort.each do |name, fields|
        append_performance_rows(csv, mappings, 'target', name, fields,
                                "performance.targets.#{name}", 'target')
      end
      qos = performance.fetch('qos', {})
      append_performance_rows(csv, mappings, 'qos', 'fabric',
                              qos.reject { |field, _| %w[masters targets].include?(field) },
                              'performance.qos', 'qos')
      qos.fetch('masters', {}).sort.each do |name, fields|
        append_performance_rows(csv, mappings, 'qos_master', name, fields,
                                "performance.qos.masters.#{name}", 'qos_master')
      end
      qos.fetch('targets', {}).sort.each do |name, fields|
        append_performance_rows(csv, mappings, 'qos_target', name, fields,
                                "performance.qos.targets.#{name}", 'qos_target')
      end
    end
  end

  def append_performance_rows(csv, mappings, scope, name, fields, path, mapping_scope)
    fields.sort.each do |field, value|
      csv << [scope, name, field, value, "#{path}.#{field}",
              mappings.fetch("#{mapping_scope}.#{field}", 'unmapped')]
    end
  end
end
