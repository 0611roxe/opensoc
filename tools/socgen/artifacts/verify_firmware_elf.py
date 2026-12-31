#!/usr/bin/env python3
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
import argparse

from socgen.lib.contracts.firmware_elf_contract import Error, verify

if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    for option, dest in (
        ("readelf", "readelf"),
        ("elf", "elf"),
        ("base", "image_base"),
        ("limit", "image_limit"),
        ("xlen", "expected_xlen"),
    ):
        parser.add_argument("--" + option, dest=dest, required=True)
    try:
        result = verify(**vars(parser.parse_args()))
    except Error as e:
        sys.exit(str(e))
    print("field\tvalue")
    for key, value in result.items():
        if any(part in key for part in ("point", "segment_start", "segment_end")):
            value = hex(value)
        print(key, value, sep="\t")
