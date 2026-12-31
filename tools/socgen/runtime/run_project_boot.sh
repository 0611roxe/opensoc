#!/usr/bin/env bash
# Generate, build and run any registered project through the common contract.
set -euo pipefail
repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)
PYTHON=$(bash "$repo_root/tools/env/python.sh")
export PYTHON
simulator=${1:?usage: run_project_boot.sh SIMULATOR PROJECT OUTPUT LOCK [SEED [GENERATED WORK]]}
project=${2:?missing PROJECT}
out=${3:?missing OUTPUT}
lock=${4:?missing LOCK}
[[ $simulator == verilator || $simulator == xsim ]] || { echo 'invalid simulator' >&2; exit 2; }
[[ ${SOCGEN_XELAB_THREADS:-2} == 2 ]] || { echo 'SOCGEN_XELAB_THREADS must be exactly 2' >&2; exit 2; }
jobs=${SOCGEN_PROJECT_BOOT_JOBS:-2}
[[ $jobs =~ ^[1-9][0-9]*$ && $jobs -le 16 ]] || { echo 'SOCGEN_PROJECT_BOOT_JOBS must be 1..16' >&2; exit 2; }
project=$(realpath "$project")
out=$(realpath -m "$out")
lock=$(realpath -m "$lock")
generated=$(realpath -m "${6:-$out/generated}")
work=$(realpath -m "${7:-$out/simulation}")
# Validate before clearing build artifacts. In particular, never erase an input.
[[ -f $project && ! -d $lock && $out == "$repo_root/build/"* && $lock == "$repo_root/build/"* &&
   ( ! -e $out || -d $out ) && ( ! -e $lock || -f $lock ) &&
   $project != "$out" && $project != "$out"/* && $project != "$lock" && $lock != "$out" &&
   $out != "$lock"/* && $lock != "$out/"* ]] || {
  echo 'unsafe project boot output or lock: both must be below build/, separate from inputs, and the lock must be outside output' >&2
  exit 2
}
if [[ ${SOCGEN_MEMORY_GUARD_ACTIVE:-0} != 1 ]]; then
  exec env PROJECT_MEMORY_LIMIT_GIB="${PROJECT_MEMORY_LIMIT_GIB:-512}" \
    HOST_MEMORY_SOFT_PERCENT="${HOST_MEMORY_SOFT_PERCENT:-60}" \
    HOST_MEMORY_HARD_PERCENT="${HOST_MEMORY_HARD_PERCENT:-65}" SOCGEN_XELAB_THREADS=2 \
    bash "$repo_root/sim/xsim/common/run_with_memory_guard.sh" bash "$0" "$@"
fi
[[ ! -e $out ]] || find "$out" -depth -delete
# Allocation locks persist across disposable runs to preserve locked_auto
# addresses and IRQs when the project changes.
mkdir -p "$out" "$(dirname "$lock")"
stage=generate
printf '%s\n' "$project" "$simulator" >"$out/.socgen-run"
finish_project() {
  local status=$? result_tmp
  if (( status != 0 )); then
    rm -f "$out/PASS" "$out/.result.pending.tsv"
    result_tmp=$(mktemp "$out/.result.XXXXXX")
    printf 'field\tvalue\nstatus\tFAIL\nsimulator\t%s\nstage\t%s\nexit_code\t%s\n' \
      "$simulator" "$stage" "$status" >"$result_tmp"
    mv "$result_tmp" "$out/result.tsv"
  fi
  exit "$status"
}
trap finish_project EXIT
if ! "$PYTHON" "$repo_root/tools/socgen/socgen.py" generate --update-lock --replace \
  --project "$project" --lock "$lock" --out "$generated" >"$out/generate.log" 2>&1; then
  tail -n 20 "$out/generate.log" >&2
  exit 1
fi
sha256sum "$lock" >"$out/lock.log"
stage=simulation
if ! bash "$repo_root/tools/socgen/runtime/run_generated_project.sh" \
    "$generated" "$work" "$simulator" all "${5:-}" >"$out/runner.log" 2>&1; then
  echo "project boot failed; see $out/runner.log and $work/" >&2
  tail -n 40 "$out/runner.log" >&2
  exit 1
fi
stage=organize
grep '^SOCGEN_.*VERIFY_PASS ' "$out/runner.log" >"$out/verify.log"
if [[ $work != "$out/simulation" ]]; then
  cp -a --reflink=auto "$work" "$out/simulation"
  rm -f "$out/simulation/.socgen-project"
fi
"$PYTHON" "$repo_root/tools/socgen/artifacts/organize_project_output.py" "$out" "$project" "$generated" >"$out/organize.log" 2>&1
mv "$out/organize.log" "$out/audit/organize.log"
"$PYTHON" -c '
import csv,sys,hashlib,yaml
from pathlib import Path
out,project,lock=map(Path,sys.argv[1:4])
with (out/"simulation/result.tsv").open() as f:rows=list(csv.reader(f,delimiter="\t"))
if dict(rows[1:]).get("status")!="PASS":sys.exit("missing shared runner PASS")
config=yaml.safe_load((out/"contracts/simulation_contract.yaml").read_text())["config"]
files={"project_sha256":project,"allocation_lock_sha256":lock,"resolved_ir_sha256":out/"config/resolved_ir.yaml","design_top_sha256":out/"rtl"/(config+"_design_top.sv"),"firmware_sha256":out/"simulation/firmware/firmware.elf"}
for field,path in files.items():rows.append([field,hashlib.sha256(path.read_bytes()).hexdigest() if path.is_file() else "none"])
if sys.argv[4]=="xsim":rows.append(["threads","2"])
with (out/".result.pending.tsv").open("w") as f:csv.writer(f,delimiter="\t",lineterminator="\n").writerows(rows)
' "$out" "$project" "$lock" "$simulator"
stage=layout_verify
"$PYTHON" "$repo_root/tools/socgen/artifacts/verify_project_output_layout.py" "$out" --pending >"$out/audit/layout_verify.log" 2>&1
mv "$out/.result.pending.tsv" "$out/result.tsv"
printf 'PASS\n' >"$out/PASS"
printf 'SOCGEN_PROJECT_BOOT_%s_PASS %s\n' "${simulator^^}" "$(awk -F '\t' '$1 == "marker" { print $2 }' "$out/result.tsv")"
