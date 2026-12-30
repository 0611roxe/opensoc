#!/usr/bin/env ruby
# frozen_string_literal: true

require 'optparse'
require_relative '../lib/contracts/firmware_elf_contract'

options = {}
OptionParser.new do |parser|
  parser.on('--readelf PATH') { |value| options[:readelf] = value }
  parser.on('--elf PATH') { |value| options[:elf] = value }
  parser.on('--base ADDRESS') { |value| options[:image_base] = value }
  parser.on('--limit ADDRESS') { |value| options[:image_limit] = value }
  parser.on('--xlen BITS', Integer) { |value| options[:expected_xlen] = value }
end.parse!

required = %i[readelf elf image_base image_limit expected_xlen]
missing = required.reject { |key| options.key?(key) }
abort "SOCGEN-E610 firmware ELF verifier is missing: #{missing.join(', ')}" unless missing.empty?

begin
  result = SocgenFirmwareElfContract.verify(**options)
  puts "field\tvalue"
  result.each do |key, value|
    formatted = key.include?('point') || key.include?('segment_start') || key.include?('segment_end') ?
      format('0x%x', value) : value
    puts "#{key}\t#{formatted}"
  end
rescue SocgenFirmwareElfContract::Error => error
  warn error.message
  exit 2
end
