#!/usr/bin/env bash
# Run the selected configuration without a CPU or firmware.
set -euo pipefail
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)
simulator=${1:?usage: run_topology.sh SIMULATOR GENERATED}
generated=$(realpath "${2:?missing GENERATED}")
[[ $simulator == verilator || $simulator == xsim ]] || { echo 'expected verilator or xsim' >&2; exit 2; }
name=$(ruby -ryaml -e 'puts YAML.safe_load_file(ARGV[0]).fetch("config")' "$generated/lock.yaml")
[[ $name =~ ^[A-Za-z][A-Za-z0-9_]*$ ]] || { echo 'invalid configuration name' >&2; exit 2; }
runs="$root/build/socgen/runs"
mkdir -p "$runs"
work=$(mktemp -d "$runs/${name}_${simulator}.XXXXXXXX")
echo "SOCGEN_RUN_DIR=$work"
if [[ -f "$generated/generated/${name}_typed_chain_smoke.sv" ]]; then
  exec bash "$root/tools/socgen/runtime/run_fabric.sh" "$simulator" "$generated" "$name" "$work"
fi
if [[ $simulator == verilator ]]; then
  cd "$generated"
  top="socgen_${name}_smoke"
  verilator --binary --timing -j 2 -f smoke.f --Mdir "$work/obj" --top-module "$top" \
    >"$work/compile.log" 2>&1 || { tail -n 40 "$work/compile.log" >&2; exit 1; }
  "$work/obj/V$top" 2>&1 | tee "$work/run.log"
else
  cd "$work"
  vivado -mode batch -notrace -source "$root/tools/socgen/backends/vivado_smoke.tcl" \
    -tclargs "$generated" 2>&1 | tee "$work/run.log"
  grep -q '^SOCGEN_VIVADO_PASS ' "$work/run.log"
fi
for marker in WIRING_CONTRACT TARGET_INSTANCE_CONTRACT CONTROL_BINDING_CONTRACT SMOKE; do
  grep -q "^SOCGEN_${marker}_PASS " "$work/run.log" || { echo "missing $marker result" >&2; exit 1; }
done
echo "SOCGEN_TOPOLOGY_PASS simulator=$simulator config=$name" | tee "$work/PASS"
