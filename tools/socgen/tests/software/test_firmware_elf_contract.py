import re
import unittest

import socgen.lib.contracts.firmware_elf_contract as firmware_elf_contract
from socgen.lib.support import items, lookup, replace_text, stringify


class TestFirmwareElfContract(unittest.TestCase):
    def test_contract(self):
        HEADER32 = "Class:                             ELF32\nMachine:                           RISC-V\nEntry point address:               0x1000000\n"
        PROGRAM = "Type           Offset   VirtAddr   PhysAddr   FileSiz MemSiz  Flg Align\nLOAD           0x001000 0x01000000 0x01000000 0x00100 0x00180 R E 0x1000\nLOAD           0x002000 0x01000180 0x01000180 0x00080 0x00280 RW  0x1000\n"
        result = firmware_elf_contract.verify_text(
            header=HEADER32,
            program_headers=PROGRAM,
            image_base=16777216,
            image_limit=16778240,
            expected_xlen=32,
        )
        if not (
            result.get("load_segment_start") == 16777216
            and result.get("load_segment_end_exclusive") == 16778240
            and (result.get("load_segment_count") == 2)
            and (result.get("load_executable_segment_count") == 1)
            and (result.get("entry_in_executable_segment") is True)
        ):
            self.fail("firmware ELF contract positive mismatch")
        negatives = {
            "entry_outside": [
                replace_text(HEADER32, "0x1000000", "0x1000400", 1),
                PROGRAM,
                "outside boot memory",
            ],
            "entry_nonexec": [
                replace_text(HEADER32, "0x1000000", "0x1000180", 1),
                PROGRAM,
                "not inside an executable",
            ],
            "segment_below": [
                HEADER32,
                replace_text(
                    PROGRAM, re.compile("0x01000000 0x01000000"), "0x00fff000 0x00fff000", 1
                ),
                "starts below",
            ],
            "segment_overflow": [
                HEADER32,
                replace_text(PROGRAM, "0x00080 0x00280", "0x00080 0x00281", 1),
                "exceeds boot memory",
            ],
            "file_gt_mem": [
                HEADER32,
                replace_text(PROGRAM, "0x00100 0x00180", "0x00181 0x00180", 1),
                "file size exceeds",
            ],
            "no_exec": [
                HEADER32,
                replace_text(PROGRAM, "R E 0x1000", "R   0x1000", 1),
                "not inside an executable",
            ],
            "wrong_class": [replace_text(HEADER32, "ELF32", "ELF64", 1), PROGRAM, "class mismatch"],
            "wrong_machine": [
                replace_text(HEADER32, "RISC-V", "ARM", 1),
                PROGRAM,
                "machine mismatch",
            ],
            "no_load": [HEADER32, lookup(PROGRAM.splitlines(True), 0), "no loadable segment"],
        }
        for label, (header, program, message) in items(negatives):
            try:
                firmware_elf_contract.verify_text(
                    header=header,
                    program_headers=program,
                    image_base=16777216,
                    image_limit=16778240,
                    expected_xlen=32,
                )
                self.fail(f"{label} firmware ELF negative unexpectedly passed")
            except firmware_elf_contract.Error as error:
                if message not in stringify(error):
                    self.fail(f"{label} diagnostic mismatch: {error}")
        print(
            f"SOCGEN_FIRMWARE_ELF_CONTRACT_PASS exact_fill=1 segments=2 executable=1 negatives={len(negatives)}"
        )
