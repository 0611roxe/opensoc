"""Limit lint waivers to imported third-party RTL and headers."""

import json
import sys
from pathlib import Path

RULES = """ASCRANGE BLKANDNBLK CASEINCOMPLETE DECLFILENAME EOFNEWLINE GENUNNAMED
IMPLICIT IMPORTSTAR LATCH PINCONNECTEMPTY PINMISSING SELRANGE SYMRSVDWORD
SYNCASYNCNET TIMESCALEMOD UNDRIVEN UNOPTFLAT UNSIGNED UNUSEDPARAM
UNUSEDSIGNAL VARHIDDEN WIDTHCONCAT WIDTHEXPAND WIDTHTRUNC""".split()


def main(filelist, output):
    paths = {
        Path(line.strip()).resolve()
        for line in filelist.read_text().splitlines()
        if line.strip() and not line.strip().startswith(("+", "-"))
    }
    sources = {p for p in paths if p.is_file() and "/rtl/third_party/" in str(p)}
    roots = {Path(str(p).split("/rtl/third_party/")[0]) / "rtl/third_party" for p in sources}
    sources.update(
        p.resolve()
        for root in roots
        for p in root.rglob("*")
        if p.suffix in (".svh", ".vh") and p.is_file()
    )
    lines = [
        "// Generated ownership-scoped waivers for imported RTL. Do not edit.",
        "`verilator_config",
        "",
    ]
    for path in sorted(sources):
        for rule in RULES:
            lines.append(f'lint_off -rule {rule} -file {json.dumps("*" + str(path))} -match "*"')
    output.write_text("\n".join(lines) + "\n")
    print(f"SOCGEN_VERILATOR_EXTERNAL_WAIVERS_PASS sources={len(sources)} rules={len(RULES)}")


if __name__ == "__main__":
    main(*map(Path, sys.argv[1:]))
