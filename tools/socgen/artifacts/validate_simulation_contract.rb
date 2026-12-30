#!/usr/bin/env ruby
# frozen_string_literal: true

require 'yaml'
require_relative '../lib/contracts/simulation_contract_validator'

root = ARGV.shift
abort 'usage: validate_simulation_contract.rb GENERATED_OUT' unless root && ARGV.empty?

begin
  root = File.realpath(root)
  contract = YAML.safe_load(
    File.read(File.join(root, 'generated', 'simulation_contract.yaml')),
    permitted_classes: [], aliases: false
  )
  ir = YAML.safe_load(File.read(File.join(root, 'resolved_ir.yaml')), permitted_classes: [], aliases: false)
  validated = SocgenSimulationContractValidator.validate(contract, ir: ir, output_root: root)
  puts "SOCGEN_SIMULATION_CONTRACT_PASS config=#{validated.fetch('config')} schema=#{validated.fetch('schema')}"
rescue Psych::Exception, Errno::ENOENT => error
  warn "SOCGEN_SIMULATION_CONTRACT_ERROR SOCGEN-E610 #{error.message.lines.first.strip}"
  exit 2
rescue SocgenSimulationContractValidator::Error => error
  warn "SOCGEN_SIMULATION_CONTRACT_ERROR #{error.formatted}"
  exit 2
end
