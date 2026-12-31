#!/usr/bin/env python3
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
from socgen.lib.artifacts.filelist_materializer import Error, materialize

if __name__ == "__main__":
    if len(sys.argv) != 3:
        sys.exit("usage: materialize_filelist.py INPUT BASE_DIR")
    try:
        sys.stdout.write(materialize(Path(sys.argv[1]).read_text(), base_dir=sys.argv[2]))
    except (OSError, Error) as e:
        sys.exit(f"SOCGEN_FILELIST_MATERIALIZE_ERROR {e}")
