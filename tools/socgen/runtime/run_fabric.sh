#!/usr/bin/env bash
# Run the generated typed-fabric test in a separate build directory.
set -euo pipefail
root=$(cd "$(dirname "$0")/../../.." && pwd)
PYTHON=$(bash "$root/tools/env/python.sh")
export PYTHON
simulator=$1 generated=$2 name=$3 work=$4
action=${5:-all}
top="socgen_${name}_typed_chain_smoke"
cd "$work"
management=$("$PYTHON" -c 'import sys,yaml; print(str(yaml.safe_load(open(sys.argv[1])).get("features",{}).get("runtime_config",{}).get("enabled",False)).lower())' "$generated/normalized.yaml")
modes=(0)
if [[ $management == true ]]; then modes=(0 1 2); fi
if [[ $action != run ]]; then
  materialize="$root/tools/socgen/artifacts/materialize_filelist.py"
  if [[ $simulator == verilator ]]; then
    "$PYTHON" "$materialize" "$generated/verilator.f" "$generated" >inputs.f
    verilator --binary --timing --timescale 1ns/1ps -j 2 -Wno-fatal -DCOMMON_CELLS_ASSERTS_OFF \
      --top-module "$top" -f inputs.f >compile.log 2>&1 || { tail -40 compile.log >&2; exit 1; }
  else
    "$PYTHON" "$materialize" "$generated/vivado.f" "$generated" >inputs.f
    xvlog --sv --relax -d XSIM -d COMMON_CELLS_ASSERTS_OFF -f inputs.f >compile.log 2>&1 ||
      { tail -40 compile.log >&2; exit 1; }
    xelab --mt 2 --timescale 1ns/1ps -s fabric_sim "work.$top" >elab.log 2>&1 ||
      { tail -40 elab.log >&2; exit 1; }
  fi
  if [[ $action == build ]]; then exit 0; fi
fi
for mode in "${modes[@]}"; do
  log="por_$mode.log"
  if [[ $simulator == verilator ]]; then
    "obj_dir/V$top" "+POR_MODE=$mode" +POR_SKEW_CYCLES=4 +MANAGEMENT_PHASE_NS=1 2>&1 | tee "$log"
  else
    xsim fabric_sim -testplusarg "POR_MODE=$mode" -testplusarg POR_SKEW_CYCLES=4 \
      -testplusarg MANAGEMENT_PHASE_NS=1 -runall 2>&1 | tee "$log"
  fi
  grep -q '^SOCGEN_TYPED_CHAIN_SMOKE_PASS ' "$log"
  if [[ $management == true ]]; then
    grep -q "^SOCGEN_MANAGEMENT_CDC_POR_PASS .*por_mode=$mode skew=4" "$log"
    grep -q '^SOCGEN_AXI_RUNTIME_CONFIG_DATA_PASS ' "$log"
  fi
done
echo "SOCGEN_FABRIC_PASS simulator=$simulator config=$name cases=${#modes[@]}" | tee PASS
