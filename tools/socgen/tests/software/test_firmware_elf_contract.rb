#!/usr/bin/env ruby
# frozen_string_literal: true

require_relative '../../lib/contracts/firmware_elf_contract'

HEADER32 = <<~TEXT
  Class:                             ELF32
  Machine:                           RISC-V
  Entry point address:               0x1000000
TEXT
PROGRAM = <<~TEXT
  Type           Offset   VirtAddr   PhysAddr   FileSiz MemSiz  Flg Align
  LOAD           0x001000 0x01000000 0x01000000 0x00100 0x00180 R E 0x1000
  LOAD           0x002000 0x01000180 0x01000180 0x00080 0x00280 RW  0x1000
TEXT

result = SocgenFirmwareElfContract.verify_text(
  header: HEADER32, program_headers: PROGRAM,
  image_base: 0x0100_0000, image_limit: 0x0100_0400, expected_xlen: 32
)
abort 'firmware ELF contract positive mismatch' unless
  result['load_segment_start'] == 0x0100_0000 &&
  result['load_segment_end_exclusive'] == 0x0100_0400 &&
  result['load_segment_count'] == 2 && result['load_executable_segment_count'] == 1 &&
  result['entry_in_executable_segment'] == true

negatives = {
  'entry_outside' => [HEADER32.sub('0x1000000', '0x1000400'), PROGRAM, 'outside boot memory'],
  'entry_nonexec' => [HEADER32.sub('0x1000000', '0x1000180'), PROGRAM, 'not inside an executable'],
  'segment_below' => [HEADER32, PROGRAM.sub(/0x01000000 0x01000000/, '0x00fff000 0x00fff000'), 'starts below'],
  'segment_overflow' => [HEADER32, PROGRAM.sub('0x00080 0x00280', '0x00080 0x00281'), 'exceeds boot memory'],
  'file_gt_mem' => [HEADER32, PROGRAM.sub('0x00100 0x00180', '0x00181 0x00180'), 'file size exceeds'],
  'no_exec' => [HEADER32, PROGRAM.sub('R E 0x1000', 'R   0x1000'), 'not inside an executable'],
  'wrong_class' => [HEADER32.sub('ELF32', 'ELF64'), PROGRAM, 'class mismatch'],
  'wrong_machine' => [HEADER32.sub('RISC-V', 'ARM'), PROGRAM, 'machine mismatch'],
  'no_load' => [HEADER32, PROGRAM.lines.first, 'no loadable segment']
}
negatives.each do |label, (header, program, message)|
  begin
    SocgenFirmwareElfContract.verify_text(
      header: header, program_headers: program,
      image_base: 0x0100_0000, image_limit: 0x0100_0400, expected_xlen: 32
    )
    abort "#{label} firmware ELF negative unexpectedly passed"
  rescue SocgenFirmwareElfContract::Error => error
    abort "#{label} diagnostic mismatch: #{error.message}" unless error.message.include?(message)
  end
end

puts "SOCGEN_FIRMWARE_ELF_CONTRACT_PASS exact_fill=1 segments=2 executable=1 negatives=#{negatives.length}"
