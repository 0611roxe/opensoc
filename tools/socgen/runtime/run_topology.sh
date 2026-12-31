#!/usr/bin/env bash
# Build or run a firmware-free configuration. Two arguments run both stages.
set -euo pipefail
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)
PYTHON=$(bash "$root/tools/env/python.sh")
export PYTHON
simulator=${1:?usage: run_topology.sh SIMULATOR GENERATED [build|run|all] [WORK]}
generated=$(realpath "${2:?missing GENERATED}")
action=${3:-all}
[[ $simulator == verilator || $simulator == xsim ]] || { echo 'expected verilator or xsim' >&2; exit 2; }
[[ $action == all || $action == build || $action == run ]] || { echo 'expected build, run or all' >&2; exit 2; }
"$PYTHON" "$root/tools/socgen/socgen.py" --verify "$generated"
name=$("$PYTHON" -c 'import sys,yaml; print(yaml.safe_load(open(sys.argv[1]))["config"])' "$generated/lock.yaml")
[[ $name =~ ^[A-Za-z][A-Za-z0-9_]*$ ]] || { echo 'invalid configuration name' >&2; exit 2; }
if [[ -n ${4:-} ]]; then
  work=$(realpath -m "$4")
  [[ $work == "$root/build/"* && $work != "$generated" && $work != "$generated/"* &&
     $generated != "$work/"* ]] || { echo 'invalid simulation work directory' >&2; exit 2; }
else
  [[ $action == all ]] || { echo 'pass WORK for split stages' >&2; exit 2; }
  mkdir -p "$root/build/socgen/runs"
  work=$(mktemp -d "$root/build/socgen/runs/${name}_${simulator}.XXXXXXXX")
fi
echo "SOCGEN_RUN_DIR=$work"
fabric=false
if [[ -f "$generated/generated/${name}_typed_chain_smoke.sv" ]]; then fabric=true; fi
top="socgen_${name}_smoke"
tcl="$root/tools/socgen/backends/vivado_smoke.tcl"
fabric_runner="$root/tools/socgen/runtime/run_fabric.sh"
# Check the executable as well as the receipt. A missing snapshot must
# never turn a run-only request into a compilation.
if [[ $simulator == verilator ]]; then
  model="$work/obj/V$top"
  if [[ $fabric == true ]]; then model="$work/obj_dir/Vsocgen_${name}_typed_chain_smoke"; fi
else
  model="$work/xsim.dir/${top}_sim/xsimk"
  if [[ $fabric == true ]]; then model="$work/xsim.dir/fabric_sim/xsimk"; fi
fi
stale() {
  echo 'Missing or stale simulation build. Run make soc-build with the same input and simulator.' >&2
  exit 2
}
rm -f "$work/PASS"
if [[ $action == run && ! -x $model ]]; then stale; fi
tool_version=$("$simulator" --version)
signature=$(
  { printf '%s\n' "$simulator" "$tool_version"
    sha256sum "$generated/lock.yaml" "$root/tools/socgen/runtime/run_topology.sh" "$fabric_runner" "$tcl"
  } | sha256sum | cut -d' ' -f1
)
if [[ -x $model && -f $work/BUILD_PASS && $(<"$work/BUILD_PASS") == "$signature" &&
      ( $action == run || ${SOCGEN_COMPILE_CACHE:-1} == 1 ) ]]; then
  echo "SOCGEN_BUILD_REUSED simulator=$simulator work=$work"
elif [[ $action == run ]]; then
  stale
else
  mkdir -p "$work"
  printf '%s\n' "$simulator" "$generated" >"$work/.socgen-config"
  rm -f "$work/BUILD_PASS" "$work/PASS"
  if [[ $fabric == true ]]; then
    bash "$fabric_runner" "$simulator" "$generated" "$name" "$work" build
  elif [[ $simulator == verilator ]]; then
    (cd "$generated" && verilator --binary --timing -j 2 -f smoke.f --Mdir "$work/obj" --top-module "$top") \
      >"$work/compile.log" 2>&1 || { tail -n 40 "$work/compile.log" >&2; exit 1; }
  else
    (cd "$work" && vivado -mode batch -notrace -source "$tcl" -tclargs "$generated" build) \
      >"$work/compile.log" 2>&1 || { tail -n 40 "$work/compile.log" >&2; exit 1; }
  fi
  [[ -x $model ]] || { echo "Missing compiled model: $model" >&2; exit 1; }
  echo "$signature" >"$work/BUILD_PASS"
fi
if [[ $action != run ]]; then
  echo "SOCGEN_CONFIG_BUILD_PASS config=$name simulator=$simulator work=$work"
  if [[ $action == build ]]; then exit 0; fi
fi
if [[ $fabric == true ]]; then
  exec bash "$fabric_runner" "$simulator" "$generated" "$name" "$work" run
fi
cd "$work"
if [[ $simulator == verilator ]]; then
  "obj/V$top" 2>&1 | tee run.log
else
  vivado -mode batch -notrace -source "$tcl" -tclargs "$generated" run 2>&1 | tee run.log
  grep -q '^SOCGEN_VIVADO_PASS ' run.log
fi
for marker in WIRING_CONTRACT TARGET_INSTANCE_CONTRACT CONTROL_BINDING_CONTRACT SMOKE; do
  grep -q "^SOCGEN_${marker}_PASS " run.log || { echo "missing $marker result" >&2; exit 1; }
done
echo "SOCGEN_TOPOLOGY_PASS simulator=$simulator config=$name" | tee PASS
