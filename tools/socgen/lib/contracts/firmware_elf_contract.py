import re
import subprocess

from socgen.lib.support import (
    has_value,
    inspect_value,
    lookup,
    match_pattern,
    parse_int,
    split_text,
    stringify,
)


class Error(Exception):
    pass


def verify(*, readelf, elf, image_base, image_limit, expected_xlen):
    header = run(readelf, "-hW", elf)
    program_headers = run(readelf, "-lW", elf)
    return verify_text(
        header=header,
        program_headers=program_headers,
        image_base=image_base,
        image_limit=image_limit,
        expected_xlen=expected_xlen,
    )


def verify_text(*, header, program_headers, image_base, image_limit, expected_xlen):
    try:
        base = unsigned(image_base, "image base")
        limit = unsigned(image_limit, "image limit")
        if not limit > base:
            fail_contract("image limit must be greater than image base")
        xlen = parse_int(expected_xlen)
        if xlen not in [32, 64]:
            fail_contract("expected XLEN must be 32 or 64")
        elf_class = match(header, re.compile("Class:\\s+(ELF\\d+)"), "ELF class")
        machine = match(header, re.compile("Machine:\\s+([^\\r\\n]+)"), "ELF machine").strip()
        entry_text = match(
            header, re.compile("Entry point address:\\s+(0x[0-9a-fA-F]+)"), "ELF entry point"
        )
        if elf_class != f"ELF{stringify(xlen)}":
            fail_contract(
                f"ELF class mismatch: expected ELF{stringify(xlen)} actual {stringify(elf_class)}"
            )
        if machine != "RISC-V":
            fail_contract(f"ELF machine mismatch: {stringify(machine)}")
        entry = unsigned(entry_text, "ELF entry point")

        def build_segment(line):
            fields = split_text(line.strip())
            if lookup(fields, 0) != "LOAD":
                return None
            if len(fields) < 8:
                fail_contract(f"malformed PT_LOAD row: {stringify(line.strip())}")
            start_address = unsigned(fields[3], "PT_LOAD physical address")
            file_size = unsigned(fields[4], "PT_LOAD file size")
            memory_size = unsigned(fields[5], "PT_LOAD memory size")
            flags = "".join(map(stringify, fields[6:-1]))
            if not match_pattern(flags, re.compile("\\A[RWE]+\\Z")):
                fail_contract(f"PT_LOAD has invalid flags {inspect_value(flags)}")
            if file_size > memory_size:
                fail_contract("PT_LOAD file size exceeds memory size")
            if not memory_size > 0:
                fail_contract("PT_LOAD memory size must be positive")
            end_address = start_address + memory_size
            if not end_address > start_address:
                fail_contract("PT_LOAD address arithmetic overflow")
            if start_address < base:
                fail_contract(
                    "PT_LOAD starts below boot memory: start=0x%x base=0x%x" % (start_address, base)
                )
            if end_address > limit:
                fail_contract(
                    "PT_LOAD exceeds boot memory: end=0x%x limit=0x%x" % (end_address, limit)
                )
            return {"start": start_address, "end": end_address, "flags": flags}

        segments = [
            entry
            for entry in (build_segment(line) for line in program_headers.splitlines())
            if entry is not None and entry is not False
        ]
        if not segments:
            fail_contract("ELF has no loadable segment")
        load_start = min([segment["start"] for segment in segments])
        load_end = max([segment["end"] for segment in segments])
        if load_start != base:
            fail_contract("LOAD address mismatch: configured=0x%x actual=0x%x" % (base, load_start))
        if not (entry >= base and entry < limit):
            fail_contract("ELF entry point is outside boot memory: entry=0x%x" % (entry,))
        executable = [segment for segment in segments if "E" in segment["flags"]]
        entry_segment = next(
            (
                segment
                for segment in executable
                if entry >= segment["start"] and entry < segment["end"]
            ),
            None,
        )
        if not has_value(entry_segment):
            fail_contract(
                "ELF entry point is not inside an executable PT_LOAD: entry=0x%x" % (entry,)
            )
        return {
            "elf_class": elf_class,
            "elf_machine": machine,
            "elf_entry_point": entry,
            "load_segment_start": load_start,
            "load_segment_end_exclusive": load_end,
            "load_segment_count": len(segments),
            "load_executable_segment_count": len(executable),
            "entry_in_executable_segment": True,
        }
    except ValueError as error:
        return fail_contract(stringify(error))


def run(command, *arguments):
    try:
        result = subprocess.run([command, *arguments], capture_output=True, text=True)
        if result.returncode:
            fail_contract(f"readelf failed: {result.stderr.strip()}")
        return result.stdout
    except OSError as error:
        return fail_contract(f"readelf cannot be executed: {error}")


def match(text, pattern, label):
    match = pattern.search(text)
    if match is None:
        fail_contract(f"{label} is missing")
    return match[1]


def unsigned(value, label):
    try:
        if type(value) is int:
            number = value
        else:
            number = parse_int(stringify(value), 0)
        if number < 0:
            fail_contract(f"{label} must be non-negative")
        return number
    except ValueError:
        return fail_contract(f"{label} is not an integer: {inspect_value(value)}")


def fail_contract(message):
    raise Error(f"SOCGEN-E610 firmware ELF contract failed: {message}")
