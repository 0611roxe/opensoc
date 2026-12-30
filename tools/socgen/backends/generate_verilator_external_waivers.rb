#!/usr/bin/env ruby
# frozen_string_literal: true

# Materializes exact-file waivers for imported RTL selected by a generated
# project. This keeps processor/vendor sources read-only without globally
# suppressing the same diagnostics in framework-owned RTL.

RULES = %w[
  ASCRANGE BLKANDNBLK CASEINCOMPLETE DECLFILENAME EOFNEWLINE GENUNNAMED
  IMPLICIT IMPORTSTAR LATCH PINCONNECTEMPTY PINMISSING SELRANGE SYMRSVDWORD
  SYNCASYNCNET TIMESCALEMOD UNDRIVEN UNOPTFLAT UNSIGNED UNUSEDPARAM
  UNUSEDSIGNAL VARHIDDEN WIDTHCONCAT WIDTHEXPAND WIDTHTRUNC
].freeze

abort 'usage: generate_verilator_external_waivers.rb FILELIST OUTPUT' unless ARGV.length == 2
filelist, output = ARGV
sources = File.readlines(filelist, chomp: true).filter_map do |line|
  path = line.strip
  next if path.empty? || path.start_with?('+', '-') || !File.file?(path)

  absolute = File.realpath(path)
  absolute if absolute.include?('/rtl/third_party/')
end.uniq.sort
roots = sources.filter_map do |source|
  prefix, separator, = source.partition('/rtl/third_party/')
  prefix unless separator.empty?
end.uniq
headers = roots.flat_map do |root|
  Dir.glob(File.join(root, 'rtl', 'third_party', '**', '*.{vh,svh}'))
end.select { |path| File.file?(path) }.map { |path| File.realpath(path) }
sources = (sources + headers).uniq.sort

escape = ->(value) { value.gsub('\\', '\\\\').gsub('"', '\\"') }
contents = [
  '// Generated ownership-scoped waivers for imported RTL. Do not edit.',
  '`verilator_config', ''
]
sources.each do |source|
  matcher = "*#{escape.call(source)}"
  RULES.each { |rule| contents << %(lint_off -rule #{rule} -file "#{matcher}" -match "*") }
end
contents << ''
File.write(output, contents.join("\n"))
puts "SOCGEN_VERILATOR_EXTERNAL_WAIVERS_PASS sources=#{sources.length} rules=#{RULES.length}"
