#!/usr/bin/env ruby
# frozen_string_literal: true

require 'fileutils'
require 'optparse'
require_relative '../lib/contracts/cfg_abi'

root = File.expand_path('../../..', __dir__)
input = File.join(root, 'soc/ip/registers/ocn_cfg_registers.yaml')
output = File.join(root, 'rtl', 'core', 'ocn_cfg_pkg.sv')
check = false

OptionParser.new do |parser|
  parser.on('--check') { check = true }
  parser.on('--input PATH') { |value| input = File.expand_path(value) }
  parser.on('--output PATH') { |value| output = File.expand_path(value) }
end.parse!

begin
  definition = SocgenCfgAbi.load(input)
  expected = definition.sv_package
  if check
    abort "SOCGEN_CFG_ABI_ERROR stale generated package: #{output}" unless File.file?(output) && File.binread(output) == expected
    puts "SOCGEN_CFG_ABI_CHECK_PASS schema=#{definition.schema} version=0x#{format('%08x', definition.version_value)}"
  else
    FileUtils.mkdir_p(File.dirname(output))
    File.binwrite(output, expected)
    puts "SOCGEN_CFG_ABI_GENERATE_PASS output=#{output}"
  end
rescue SocgenCfgAbi::Error => error
  abort "SOCGEN_CFG_ABI_ERROR #{error.message}"
end
