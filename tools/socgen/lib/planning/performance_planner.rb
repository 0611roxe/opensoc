# frozen_string_literal: true

# Resolves synthesis-time capacities and runtime policy defaults into one
# explicit contract. It does not select adapters or emit RTL.
module SocgenPerformancePlanner
  class Error < StandardError; end

  module_function

  def plan(canonical)
    fabric = canonical.fetch('fabric')
    fabric_cfg = map(fabric.fetch('performance', {}), 'fabric.performance')
    defaults = {
      'ingress_cdc_log_depth' => bounded(fabric_cfg.fetch('ingress_cdc_log_depth', 2), 1, 4,
                                         'fabric.performance.ingress_cdc_log_depth'),
      'target_cdc_log_depth' => bounded(fabric_cfg.fetch('target_cdc_log_depth', 2), 1, 4,
                                        'fabric.performance.target_cdc_log_depth'),
      'ingress_cdc_sync_stages' => bounded(fabric_cfg.fetch('ingress_cdc_sync_stages', 2), 2, 4,
                                            'fabric.performance.ingress_cdc_sync_stages'),
      'target_cdc_sync_stages' => bounded(fabric_cfg.fetch('target_cdc_sync_stages', 2), 2, 4,
                                           'fabric.performance.target_cdc_sync_stages'),
      'max_master_transactions' => bounded(fabric_cfg.fetch('max_master_transactions', 8), 1, 32,
                                            'fabric.performance.max_master_transactions'),
      'max_target_transactions' => bounded(fabric_cfg.fetch('max_target_transactions', 4), 1, 32,
                                            'fabric.performance.max_target_transactions'),
      'target_queue_depth' => fifo_depth(fabric_cfg.fetch('target_queue_depth', 0),
                                         'fabric.performance.target_queue_depth'),
      'register_slices' => bounded(fabric_cfg.fetch('register_slices', 0), 0, 2,
                                   'fabric.performance.register_slices')
    }
    masters = canonical.fetch('masters').to_h do |master|
      name = master.fetch('name')
      cfg = map(master.fetch('performance', {}), "master #{name}.performance")
      posted = cfg.fetch('posted_write_enable', false)
      write_sanitizer = cfg.fetch('write_sanitizer_enable', false)
      error("master #{name}.performance.posted_write_enable must be boolean") unless [true, false].include?(posted)
      error("master #{name}.performance.write_sanitizer_enable must be boolean") unless
        [true, false].include?(write_sanitizer)
      if posted && master.fetch('protocol').to_s != 'ahb_lite'
        error("master #{name} enables posted writes on non-AHB ingress")
      end
      if write_sanitizer && master.fetch('protocol').to_s != 'axi4'
        error("master #{name} enables write sanitizer on non-AXI ingress")
      end
      max_write_outstanding = bounded(cfg.fetch('max_write_outstanding', posted ? 4 : 1), 1, 32,
                                      "master #{name}.performance.max_write_outstanding")
      if write_sanitizer && max_write_outstanding != 1
        error("master #{name} write sanitizer requires max_write_outstanding=1")
      end
      [name, {
        'cdc_log_depth' => bounded(cfg.fetch('cdc_log_depth', defaults['ingress_cdc_log_depth']), 1, 4,
                                   "master #{name}.performance.cdc_log_depth"),
        'cdc_sync_stages' => bounded(cfg.fetch('cdc_sync_stages', defaults['ingress_cdc_sync_stages']), 2, 4,
                                     "master #{name}.performance.cdc_sync_stages"),
        'posted_write_enable' => posted,
        'write_sanitizer_enable' => write_sanitizer,
        'posted_write_depth' => fifo_depth(cfg.fetch('posted_write_depth', 4),
                                           "master #{name}.performance.posted_write_depth", allow_zero: false),
        'max_read_outstanding' => bounded(cfg.fetch('max_read_outstanding', 1), 1, 32,
                                          "master #{name}.performance.max_read_outstanding"),
        'max_write_outstanding' => max_write_outstanding,
        'register_slices' => bounded(cfg.fetch('register_slices', defaults['register_slices']), 0, 2,
                                     "master #{name}.performance.register_slices")
      }]
    end
    targets = canonical.fetch('targets').to_h do |name, target|
      cfg = map(target.fetch('performance', {}), "target #{name}.performance")
      endpoint_limit = target.dig('transaction', 'max_outstanding') ||
                       target.dig('capabilities', 'max_outstanding') || 1
      max_outstanding = bounded(cfg.fetch('max_outstanding', endpoint_limit), 1, 32,
                                "target #{name}.performance.max_outstanding")
      cdc_sync_stages = bounded(cfg.fetch('cdc_sync_stages', defaults['target_cdc_sync_stages']), 2, 4,
                                "target #{name}.performance.cdc_sync_stages")
      if %w[apb3 apb4 ahb_lite].include?(target.fetch('protocol').to_s) && max_outstanding > 1
        error("target #{name} protocol bridge supports only one active outstanding transaction")
      end
      if %w[apb3 apb4].include?(target.fetch('protocol').to_s) && cdc_sync_stages != 2
        error("target #{name} APB CDC provider has a fixed two-stage synchronizer")
      end
      [name, {
        'cdc_log_depth' => bounded(cfg.fetch('cdc_log_depth', defaults['target_cdc_log_depth']), 1, 4,
                                   "target #{name}.performance.cdc_log_depth"),
        'cdc_sync_stages' => cdc_sync_stages,
        'queue_depth' => fifo_depth(cfg.fetch('queue_depth', defaults['target_queue_depth']),
                                    "target #{name}.performance.queue_depth"),
        'max_outstanding' => max_outstanding,
        'register_slices' => bounded(cfg.fetch('register_slices', defaults['register_slices']), 0, 2,
                                     "target #{name}.performance.register_slices"),
        'post_limiter_register_slices' => bounded(cfg.fetch('post_limiter_register_slices', 0), 0, 2,
                                                  "target #{name}.performance.post_limiter_register_slices"),
        'b_response_slices' => bounded(cfg.fetch('b_response_slices', 0), 0, 2,
                                       "target #{name}.performance.b_response_slices"),
        'latency_budget_cycles' => bounded(cfg.fetch('latency_budget_cycles', 1_000_000), 1, 1_000_000,
                                           "target #{name}.performance.latency_budget_cycles")
      }]
    end
    features = canonical.fetch('features', {})
    qos = map(features.fetch('qos', {}), 'features.qos')
    qos_enabled = qos.fetch('enabled', false) == true
    qos_levels = qos.fetch('levels', qos_enabled ? 4 : 0)
    qos_aging_cycles = qos.fetch('aging_cycles', qos_enabled ? 128 : 0)
    qos_levels = 4 if !qos_enabled && qos_levels.to_i.zero?
    qos_aging_cycles = 128 if !qos_enabled && qos_aging_cycles.to_i.zero?
    qos_contract = {
      'enabled' => qos_enabled,
      'policy' => qos.fetch('policy', 'fixed_priority_rr_aging').to_s,
      'levels' => bounded(qos_levels, 1, 4, 'features.qos.levels'),
      'aging_cycles' => bounded(qos_aging_cycles, 1, 65_535, 'features.qos.aging_cycles'),
      'runtime_config' => qos.fetch('runtime_config', false) == true,
      'masters' => canonical.fetch('masters').to_h do |master|
        name = master.fetch('name')
        cfg = map(master.fetch('qos', {}), "master #{name}.qos")
        [name, {
          'priority' => bounded(cfg.fetch('priority', 0), 0, 3, "master #{name}.qos.priority"),
          'admission_enable' => cfg.fetch('admission_enable', true) == true
        }]
      end,
      'targets' => canonical.fetch('targets').to_h do |name, target|
        cfg = map(target.fetch('qos', {}), "target #{name}.qos")
        thresholds = cfg.fetch('aging_thresholds', qos_enabled ?
          [qos_aging_cycles, qos_aging_cycles * 2, qos_aging_cycles * 3] : [0, 0, 0])
        error("target #{name}.qos.aging_thresholds must contain three entries") unless
          thresholds.is_a?(Array) && thresholds.length == 3
        thresholds = thresholds.each_with_index.map do |value, index|
          bounded(value, 0, 1023, "target #{name}.qos.aging_thresholds[#{index}]")
        end
        [name, {
          'enabled' => cfg.fetch('enabled', qos_enabled) == true,
          'grant_quantum' => bounded(cfg.fetch('grant_quantum', 0), 0, 255,
                                     "target #{name}.qos.grant_quantum"),
          'aging_thresholds' => thresholds,
          'max_promotions' => bounded(cfg.fetch('max_promotions', qos_enabled ? 3 : 0), 0, 3,
                                      "target #{name}.qos.max_promotions")
        }]
      end
    }
    { 'fabric' => defaults, 'masters' => masters, 'targets' => targets, 'qos' => qos_contract }
  rescue KeyError => error
    raise Error, "performance planning missing #{error.key}"
  end

  def map(value, label)
    error("#{label} must be a map") unless value.is_a?(Hash)
    value
  end

  def bounded(value, minimum, maximum, label)
    number = integer(value, label)
    error("#{label} must be in #{minimum}..#{maximum}") unless number.between?(minimum, maximum)
    number
  end

  def fifo_depth(value, label, allow_zero: true)
    number = integer(value, label)
    return 0 if allow_zero && number.zero?
    error("#{label} must be a power of two in 1..16") unless number.between?(1, 16) && (number & (number - 1)).zero?
    number
  end

  def integer(value, label)
    return value if value.is_a?(Integer)
    Integer(value.to_s, 0)
  rescue ArgumentError, TypeError
    error("#{label} must be an integer")
  end

  def error(message)
    raise Error, message
  end
end
