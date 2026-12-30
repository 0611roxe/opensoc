# frozen_string_literal: true

require 'open3'

# Post-link authority for generated bare-metal images. Linker placement alone
# is insufficient: every PT_LOAD range and the executable entry point must fit
# the resolved boot-memory window.
module SocgenFirmwareElfContract
  class Error < StandardError; end

  module_function

  def verify(readelf:, elf:, image_base:, image_limit:, expected_xlen:)
    header = run(readelf, '-hW', elf)
    program_headers = run(readelf, '-lW', elf)
    verify_text(
      header: header, program_headers: program_headers,
      image_base: image_base, image_limit: image_limit, expected_xlen: expected_xlen
    )
  end

  def verify_text(header:, program_headers:, image_base:, image_limit:, expected_xlen:)
    base = unsigned(image_base, 'image base')
    limit = unsigned(image_limit, 'image limit')
    fail_contract('image limit must be greater than image base') unless limit > base
    xlen = Integer(expected_xlen)
    fail_contract('expected XLEN must be 32 or 64') unless [32, 64].include?(xlen)

    elf_class = match(header, /Class:\s+(ELF\d+)/, 'ELF class')
    machine = match(header, /Machine:\s+([^\r\n]+)/, 'ELF machine').strip
    entry_text = match(header, /Entry point address:\s+(0x[0-9a-fA-F]+)/, 'ELF entry point')
    fail_contract("ELF class mismatch: expected ELF#{xlen} actual #{elf_class}") unless elf_class == "ELF#{xlen}"
    fail_contract("ELF machine mismatch: #{machine}") unless machine == 'RISC-V'
    entry = unsigned(entry_text, 'ELF entry point')

    segments = program_headers.each_line.filter_map do |line|
      fields = line.strip.split
      next unless fields.first == 'LOAD'
      fail_contract("malformed PT_LOAD row: #{line.strip}") if fields.length < 8
      start_address = unsigned(fields.fetch(3), 'PT_LOAD physical address')
      file_size = unsigned(fields.fetch(4), 'PT_LOAD file size')
      memory_size = unsigned(fields.fetch(5), 'PT_LOAD memory size')
      flags = fields[6...-1].join
      fail_contract("PT_LOAD has invalid flags #{flags.inspect}") unless flags.match?(/\A[RWE]+\z/)
      fail_contract('PT_LOAD file size exceeds memory size') if file_size > memory_size
      fail_contract('PT_LOAD memory size must be positive') unless memory_size.positive?
      end_address = start_address + memory_size
      fail_contract('PT_LOAD address arithmetic overflow') unless end_address > start_address
      fail_contract(format('PT_LOAD starts below boot memory: start=0x%x base=0x%x', start_address, base)) if
        start_address < base
      fail_contract(format('PT_LOAD exceeds boot memory: end=0x%x limit=0x%x', end_address, limit)) if
        end_address > limit
      { 'start' => start_address, 'end' => end_address, 'flags' => flags }
    end
    fail_contract('ELF has no loadable segment') if segments.empty?
    load_start = segments.map { |segment| segment.fetch('start') }.min
    load_end = segments.map { |segment| segment.fetch('end') }.max
    fail_contract(format('LOAD address mismatch: configured=0x%x actual=0x%x', base, load_start)) unless
      load_start == base
    fail_contract(format('ELF entry point is outside boot memory: entry=0x%x', entry)) unless
      entry >= base && entry < limit
    executable = segments.select { |segment| segment.fetch('flags').include?('E') }
    entry_segment = executable.find { |segment| entry >= segment.fetch('start') && entry < segment.fetch('end') }
    fail_contract(format('ELF entry point is not inside an executable PT_LOAD: entry=0x%x', entry)) unless entry_segment

    {
      'elf_class' => elf_class, 'elf_machine' => machine, 'elf_entry_point' => entry,
      'load_segment_start' => load_start, 'load_segment_end_exclusive' => load_end,
      'load_segment_count' => segments.length,
      'load_executable_segment_count' => executable.length,
      'entry_in_executable_segment' => true
    }.freeze
  rescue ArgumentError => error
    fail_contract(error.message)
  end

  def run(command, *arguments)
    output, error, status = Open3.capture3(command, *arguments)
    fail_contract("readelf failed: #{error.strip}") unless status.success?
    output
  rescue Errno::ENOENT => error
    fail_contract("readelf cannot be executed: #{error.message}")
  end

  def match(text, pattern, label)
    value = text.match(pattern)&.captures&.first
    fail_contract("#{label} is missing") unless value
    value
  end

  def unsigned(value, label)
    number = value.is_a?(Integer) ? value : Integer(value.to_s, 0)
    fail_contract("#{label} must be non-negative") if number.negative?
    number
  rescue ArgumentError
    fail_contract("#{label} is not an integer: #{value.inspect}")
  end

  def fail_contract(message)
    raise Error, "SOCGEN-E610 firmware ELF contract failed: #{message}"
  end
end
