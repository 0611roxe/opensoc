#!/usr/bin/env ruby
# frozen_string_literal: true

require 'fileutils'
require 'optparse'
require_relative '../lib/compiler/semantic_fingerprint'

options = { report: nil }
parser = OptionParser.new do |value|
  value.banner = 'socgen_semantic_compare.rb LEFT_ARCHIVE RIGHT_ARCHIVE [--report FILE]'
  value.on('--report FILE') { |path| options[:report] = path }
end
parser.parse!(ARGV)
abort parser.to_s unless ARGV.length == 2

begin
  result = SocgenSemanticFingerprint.compare(ARGV.fetch(0), ARGV.fetch(1))
  if options[:report]
    FileUtils.mkdir_p(File.dirname(File.expand_path(options.fetch(:report))))
    File.write(options.fetch(:report), SocgenSemanticFingerprint.dump(result))
  end
  unless result.fetch('equivalent')
    first = result.fetch('differences').first
    warn "SOCGEN_SEMANTIC_COMPARE_FAIL path=#{first.fetch('path')} kind=#{first.fetch('kind')}"
    exit 2
  end
  puts "SOCGEN_SEMANTIC_COMPARE_PASS sha256=#{result.fetch('left_sha256')}"
rescue SocgenDiagnostics::Error => error
  warn error.formatted
  exit 2
end
