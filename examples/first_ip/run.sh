#!/usr/bin/env bash
# First-IP walkthrough. Only edit the workspace copy of the project.
set -euo pipefail
example=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
cd "$example/../.."
PYTHON=$(bash tools/env/python.sh)
export PYTHON
workspace="first_ip_${BASHPID}"
make soc-workspace SOCGEN_INPUTS="$example" SOCGEN_WORKSPACE="$workspace"
cd "build/workspaces/$workspace"

project=soc/projects/demo.yaml
make soc-list-ip
"${PYTHON:-python3}" tools/socgen/socgen.py add --project "$project" --type scratch_regs --name regs1
"${PYTHON:-python3}" - "$project" <<'PY'
from pathlib import Path
import sys,yaml
sys.path.insert(0,"tools")
from socgen.lib.catalog import catalog_loader, source_bundle_loader, software_provider_registry, catalog_implementation
from socgen.lib.providers.targets import default_registry

devices=yaml.safe_load(Path(sys.argv[1]).read_text())["peripherals"]
added=devices["regs1"]
expected=dict(type="scratch_regs",protocol="apb4",island="apb_sys",size=4096,address="locked_auto",irq="none",access=["core"])
if devices["regs0"]["type"]!="scratch_regs" or any(added[k]!=v for k,v in expected.items()):sys.exit("unexpected instance settings")
print(yaml.safe_dump({"peripherals":devices}))
entries=catalog_loader.load_directory("soc/catalog")
bundles=source_bundle_loader.load("soc/source_bundles.yaml",root=str(Path.cwd()))
source_bundle_loader.validate_catalog(entries,bundles)
software_provider_registry.validate_catalog(entries)
entry=entries[added["type"]]
implementation=entry["implementation"]
binding=implementation["adapter_contract"]
default_registry.build().fetch(binding["adapter"],abi=binding["abi"])
variant=catalog_implementation.select(entry)
manifest=source_bundle_loader.manifest(bundles,variant["source_bundle"])
software=software_provider_registry.fetch(implementation["software_adapter"])
paths=yaml.safe_load(Path(manifest).read_text())["sources"]+software["headers"]+software["sources"]
for p in paths:
    if not Path(p).is_file():sys.exit(f"missing example input: {p}")
print("FIRST_IP_BINDINGS_PASS adapter={} inputs={}".format(binding["adapter"],len(paths)))
PY
printf 'FIRST_IP_PASS project=%s/%s\n' "$PWD" "$project"
