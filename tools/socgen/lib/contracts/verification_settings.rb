# frozen_string_literal: true

require_relative '../diagnostics'

# Canonicalizes the verification, CDC and QoS knobs before topology planning.
# It is deliberately independent of CLI and emitters so every frontend sees
# the same defaults and range checks.
module SocgenVerificationSettings
  FIELDS = %i[
    features verification platform runtime_iterations runtime_profile
    cdc_features qos_features runtime_config_features clock_ratios random_phase
    reset_matrix fifo_states qos_enabled qos_policy qos_levels qos_aging_cycles
    qos_runtime_config
  ].freeze

  class Settings
    attr_reader(*FIELDS)

    def initialize(**values)
      unknown = values.keys - FIELDS
      missing = FIELDS - values.keys
      error("unknown settings: #{unknown.join(', ')}") unless unknown.empty?
      error("missing settings: #{missing.join(', ')}") unless missing.empty?
      FIELDS.each { |field| instance_variable_set("@#{field}", deep_freeze(values.fetch(field))) }
      freeze
    end

    private

    def deep_freeze(value)
      case value
      when Hash
        value.each { |key, child| deep_freeze(key); deep_freeze(child) }
      when Array
        value.each { |child| deep_freeze(child) }
      end
      value.freeze
    end

    def error(message)
      SocgenVerificationSettings.error(message)
    end
  end

  module_function

  def resolve(config)
    map(config, 'config')
    features = map(config.fetch('features', {}), 'features')
    verification = map(config.fetch('verification', {}), 'verification')
    platform_value = config.fetch('platform', {})
    platform = platform_value.nil? ? {} : map(platform_value, 'platform')

    runtime_iterations = integer(verification.fetch('runtime_iterations', 1),
                                 'verification.runtime_iterations')
    error('verification.runtime_iterations must be 1..100000') unless
      runtime_iterations.between?(1, 100_000)
    runtime_mode = verification.fetch('runtime_mode', 'sequential').to_s
    error("verification.runtime_mode #{runtime_mode} is unsupported") unless
      %w[sequential outstanding_read outstanding_write write_protocol].include?(runtime_mode)
    runtime_window = integer(verification.fetch('runtime_window', 1), 'verification.runtime_window')
    error('verification.runtime_window must be 1..32') unless runtime_window.between?(1, 32)
    runtime_burst_length = integer(verification.fetch('runtime_burst_length', 1),
                                   'verification.runtime_burst_length')
    error('verification.runtime_burst_length must be 1..256') unless
      runtime_burst_length.between?(1, 256)
    if runtime_burst_length != 1 && !%w[outstanding_read outstanding_write].include?(runtime_mode)
      error('verification.runtime_burst_length greater than 1 requires outstanding_read or outstanding_write')
    end
    runtime_target_stall_cycles = bounded(
      verification.fetch('runtime_target_stall_cycles', 0), 0..256,
      'verification.runtime_target_stall_cycles'
    )
    runtime_response_backpressure_period = integer(
      verification.fetch('runtime_response_backpressure_period', 0),
      'verification.runtime_response_backpressure_period'
    )
    unless runtime_response_backpressure_period.zero? ||
           runtime_response_backpressure_period.between?(2, 256)
      error('verification.runtime_response_backpressure_period must be 0 or 2..256')
    end
    runtime_aw_w_gap_cycles = bounded(
      verification.fetch('runtime_aw_w_gap_cycles', 0), 0..256,
      'verification.runtime_aw_w_gap_cycles'
    )
    runtime_response_backpressure_cycles = bounded(
      verification.fetch('runtime_response_backpressure_cycles', 0), 0..256,
      'verification.runtime_response_backpressure_cycles'
    )
    runtime_region = verification['runtime_region']&.to_s
    if runtime_region && !runtime_region.match?(/\A[a-zA-Z][a-zA-Z0-9_]*\z/)
      error('verification.runtime_region must be an identifier')
    end
    runtime_profile = {
      'runtime_mode' => runtime_mode,
      'runtime_window' => runtime_window,
      'runtime_burst_length' => runtime_burst_length,
      'runtime_target_stall_cycles' => runtime_target_stall_cycles,
      'runtime_response_backpressure_period' => runtime_response_backpressure_period,
      'runtime_aw_w_gap_cycles' => runtime_aw_w_gap_cycles,
      'runtime_response_backpressure_cycles' => runtime_response_backpressure_cycles,
      'runtime_region' => runtime_region
    }

    cdc_features = map(features.fetch('cdc', {}), 'features.cdc')
    qos_features = map(features.fetch('qos', {}), 'features.qos')
    runtime_config_features = map(features.fetch('runtime_config', {}), 'features.runtime_config')
    clock_ratios = array(cdc_features.fetch('clock_ratios', ['1:1']), 'features.cdc.clock_ratios').map do |ratio|
      value = ratio.to_s
      error("features.cdc.clock_ratios contains invalid ratio #{value}") unless
        value.match?(/\A[1-9][0-9]*:[1-9][0-9]*\z/)
      value
    end
    random_phase = boolean(cdc_features.fetch('random_phase', false), 'features.cdc.random_phase')
    reset_matrix = identifiers(cdc_features.fetch('reset_matrix', []), 'features.cdc.reset_matrix')
    fifo_states = identifiers(cdc_features.fetch('fifo_states', []), 'features.cdc.fifo_states')
    qos_enabled = boolean(qos_features.fetch('enabled', false), 'features.qos.enabled')
    qos_policy = qos_features.fetch('policy', 'disabled').to_s
    error("unsupported QoS policy #{qos_policy}") unless
      %w[disabled fixed_priority_rr_aging].include?(qos_policy)
    qos_levels = bounded(qos_features.fetch('levels', qos_enabled ? 4 : 0), 0..4,
                         'features.qos.levels')
    qos_aging_cycles = integer(qos_features.fetch('aging_cycles', qos_enabled ? 128 : 0),
                               'features.qos.aging_cycles')
    error('features.qos.aging_cycles must be non-negative') if qos_aging_cycles.negative?
    qos_runtime_config = boolean(qos_features.fetch('runtime_config', false),
                                 'features.qos.runtime_config')

    Settings.new(
      features: features, verification: verification, platform: platform,
      runtime_iterations: runtime_iterations, runtime_profile: runtime_profile,
      cdc_features: cdc_features, qos_features: qos_features,
      runtime_config_features: runtime_config_features, clock_ratios: clock_ratios,
      random_phase: random_phase, reset_matrix: reset_matrix, fifo_states: fifo_states,
      qos_enabled: qos_enabled, qos_policy: qos_policy, qos_levels: qos_levels,
      qos_aging_cycles: qos_aging_cycles, qos_runtime_config: qos_runtime_config
    )
  end

  def map(value, label)
    error("#{label} must be a map") unless value.is_a?(Hash)
    value
  end

  def array(value, label)
    error("#{label} must be an array") unless value.is_a?(Array)
    value
  end

  def integer(value, label)
    return value if value.is_a?(Integer)
    Integer(value.to_s, 0)
  rescue ArgumentError, TypeError
    error("#{label} must be an integer")
  end

  def bounded(value, range, label)
    parsed = integer(value, label)
    error("#{label} must be #{range.begin}..#{range.end}") unless range.cover?(parsed)
    parsed
  end

  def boolean(value, label)
    error("#{label} must be boolean") unless [true, false].include?(value)
    value
  end

  def identifiers(value, label)
    array(value, label).map do |entry|
      parsed = entry.to_s
      error("#{label} entry must be an identifier") unless parsed.match?(/\A[a-zA-Z][a-zA-Z0-9_]*\z/)
      parsed
    end
  end

  def error(message)
    raise SocgenDiagnostics::Error.new(
      message, code: 'SOCGEN-E100', context: 'verification settings normalization',
      hint: 'fix verification, CDC or QoS settings before topology planning'
    )
  end
end
