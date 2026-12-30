#!/usr/bin/env ruby
# frozen_string_literal: true

require_relative '../../lib/contracts/verification_settings'

settings = SocgenVerificationSettings.resolve(
  'features' => {
    'cdc' => { 'clock_ratios' => %w[1:1 2:3], 'random_phase' => true,
               'reset_matrix' => %w[por warm], 'fifo_states' => %w[empty full] },
    'qos' => { 'enabled' => true, 'policy' => 'fixed_priority_rr_aging',
               'levels' => 4, 'aging_cycles' => 128, 'runtime_config' => true },
    'runtime_config' => { 'enabled' => true }
  },
  'verification' => {
    'runtime_iterations' => 10_000, 'runtime_mode' => 'outstanding_write',
    'runtime_window' => 8, 'runtime_burst_length' => 16,
    'runtime_target_stall_cycles' => 32, 'runtime_response_backpressure_period' => 7,
    'runtime_aw_w_gap_cycles' => 1, 'runtime_response_backpressure_cycles' => 32,
    'runtime_region' => 'dsram'
  },
  'platform' => { 'kind' => 'simulation' }
)
abort 'verification settings values mismatch' unless
  settings.runtime_iterations == 10_000 && settings.runtime_profile['runtime_window'] == 8 &&
  settings.clock_ratios == %w[1:1 2:3] && settings.qos_enabled && settings.qos_levels == 4
abort 'verification settings are mutable' unless
  settings.frozen? && settings.features.frozen? && settings.runtime_profile.frozen? &&
  settings.clock_ratios.frozen?

defaults = SocgenVerificationSettings.resolve({})
abort 'verification settings defaults mismatch' unless
  defaults.runtime_iterations == 1 && defaults.runtime_profile['runtime_mode'] == 'sequential' &&
  defaults.clock_ratios == ['1:1'] && !defaults.random_phase && !defaults.qos_enabled

negative = lambda do |label, fragment|
  begin
    SocgenVerificationSettings.resolve(fragment)
    abort "#{label} unexpectedly passed"
  rescue SocgenDiagnostics::Error => error
    abort "#{label} diagnostic mismatch" unless error.code == 'SOCGEN-E100'
  end
end
negative.call('iterations', 'verification' => { 'runtime_iterations' => 0 })
negative.call('mode', 'verification' => { 'runtime_mode' => 'invalid' })
negative.call('burst mode', 'verification' => { 'runtime_burst_length' => 2 })
negative.call('backpressure period', 'verification' => { 'runtime_response_backpressure_period' => 1 })
negative.call('region', 'verification' => { 'runtime_region' => 'bad-name' })
negative.call('clock ratio', 'features' => { 'cdc' => { 'clock_ratios' => ['0:1'] } })
negative.call('qos policy', 'features' => { 'qos' => { 'policy' => 'random' } })
negative.call('qos boolean', 'features' => { 'qos' => { 'enabled' => 1 } })

puts 'SOCGEN_VERIFICATION_SETTINGS_PASS defaults=1 explicit=1 frozen=4 negatives=8'
