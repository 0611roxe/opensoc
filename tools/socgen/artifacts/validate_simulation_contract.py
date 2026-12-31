#!/usr/bin/env python3
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
from socgen.lib.contracts.simulation_contract_validator import Error, validate
from socgen.lib.support import read_yaml_file

if __name__ == "__main__":
    root = Path(sys.argv[1]).resolve()
    try:
        doc = validate(
            read_yaml_file(root / "generated/simulation_contract.yaml"),
            ir=read_yaml_file(root / "resolved_ir.yaml"),
            output_root=str(root),
        )
        print(f"SOCGEN_SIMULATION_CONTRACT_PASS config={doc['config']} schema={doc['schema']}")
    except (ValueError, Error, OSError) as e:
        sys.exit(f"SOCGEN_SIMULATION_CONTRACT_ERROR {e.formatted() if isinstance(e, Error) else e}")
