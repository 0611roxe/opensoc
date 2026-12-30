#!/usr/bin/env ruby
# frozen_string_literal: true

require 'yaml'
require 'set'

# Policies contain reviewed pin pairs, never executable Tcl or blanket waivers.
module SocgenCdcReport
  class Error < StandardError; end
  module_function

  def expected(policy)
    error('invalid CDC policy schema') unless policy.is_a?(Hash) && policy.keys.sort == %w[description name rules schema] &&
                                               policy['schema'] == 1 && policy['name'].is_a?(String) && policy['rules'].is_a?(Array)
    tuples = Set.new
    policy.fetch('rules').each do |rule|
      error('invalid CDC policy rule') unless rule.is_a?(Hash) &&
        (rule.keys - %w[id severity source destination variables]).empty? &&
        %w[id severity source destination].all? { |key| rule[key].is_a?(String) && !rule[key].empty? } &&
        rule['id'].match?(/\ACDC-\d+\z/) && %w[Critical Warning].include?(rule['severity'])
      variables = rule.fetch('variables', {})
      error('CDC policy variables must be a map') unless variables.is_a?(Hash)
      combinations = [{}]
      variables.each do |key, values|
        error('invalid CDC policy variable name') unless key.is_a?(String) && key.match?(/\A[a-z][a-z0-9_]*\z/)
        if values.is_a?(Hash)
          first, last = values.values_at('first', 'last')
          error('invalid CDC policy range') unless values.keys.sort == %w[first last] &&
            first.is_a?(Integer) && last.is_a?(Integer) && first >= 0 && last >= first && last - first < 4096
          values = (first..last).to_a
        end
        error('invalid CDC policy values') unless values.is_a?(Array) && !values.empty? && values.uniq == values &&
          values.all? { |value| value.is_a?(Integer) || value.is_a?(String) }
        error('CDC policy expansion is too large') if combinations.size * values.size > 100_000
        combinations = combinations.flat_map { |bindings| values.map { |value| bindings.merge(key.to_sym => value) } }
      end
      combinations.each do |bindings|
        tuple = [rule.fetch('id'), rule.fetch('severity'),
                 format(rule.fetch('source'), bindings), format(rule.fetch('destination'), bindings)]
        error('duplicate CDC policy tuple') unless tuples.add?(tuple)
      end
    end
    tuples
  rescue KeyError, ArgumentError => exception
    error("invalid CDC policy template: #{exception.message}")
  end

  def validate(report, policy)
    required = expected(policy)
    seen = Set.new
    report.each_line do |line|
      next unless line.match?(/^\s*\d+\s+CDC-\d+\s+(Critical|Warning)\b/)

      match = line.match(/^\s*\d+\s+(CDC-\d+)\s+(Critical|Warning)\s+.*?\s+(\S+)\s+(\S+)\s*$/)
      error("malformed CDC finding: #{line.strip}") unless match
      tuple = match.captures
      error("unwaived CDC #{tuple[1]} finding: #{line.strip}") unless required.include?(tuple)
      error("duplicate CDC waiver tuple: #{tuple.join(' ')}") unless seen.add?(tuple)
    end
    missing = required - seen
    error("CDC tuple missing: #{missing.first&.join(' ')} (#{missing.size} missing)") unless missing.empty?
    seen.size
  end

  def error(message)
    raise Error, message
  end
end

if $PROGRAM_NAME == __FILE__
  abort 'usage: validate_cdc_report.rb REPORT POLICY.yaml' unless ARGV.length == 2
  begin
    policy = YAML.safe_load(File.read(ARGV.fetch(1)), permitted_classes: [], aliases: false)
    count = SocgenCdcReport.validate(File.read(ARGV.fetch(0)), policy)
    puts "SOCGEN_CDC_REVIEW_PASS policy=#{policy.fetch('name')} tuples=#{count} unwaived=0"
  rescue SocgenCdcReport::Error, Psych::Exception, SystemCallError => error
    abort "SOCGEN_CDC_REVIEW_ERROR #{error.message}"
  end
end
