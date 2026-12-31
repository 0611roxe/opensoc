#!/usr/bin/env bash
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)
PYTHON=$(bash "$repo_root/tools/env/python.sh")
export PYTHON
generated=${1:?usage: run_generated_project_cdc_vivado.sh GENERATED OUT}
out=${2:?usage: run_generated_project_cdc_vivado.sh GENERATED OUT}
part=${FPGA_PART:-xcku5p-ffvb676-2-i}
threads=${SOCGEN_XELAB_THREADS:-2}
policy=${SOCGEN_CDC_POLICY:-}

[[ $threads == 2 ]] || { echo 'SOCGEN_XELAB_THREADS must be exactly 2' >&2; exit 2; }
generated=$(cd "$generated" && pwd)
out=$(realpath -m "$out")
[[ "$out" != "$generated" && "$out" != "$generated"/* ]] || {
  echo 'CDC output must be outside the generated artifact directory' >&2
  exit 2
}
mkdir -p "$out"

if [[ ${SOCGEN_MEMORY_GUARD_ACTIVE:-0} != 1 ]]; then
  exec env PROJECT_MEMORY_LIMIT_GIB="${PROJECT_MEMORY_LIMIT_GIB:-512}" \
    HOST_MEMORY_SOFT_PERCENT="${HOST_MEMORY_SOFT_PERCENT:-60}" \
    HOST_MEMORY_HARD_PERCENT="${HOST_MEMORY_HARD_PERCENT:-65}" \
    MEMORY_POLL_SECONDS="${MEMORY_POLL_SECONDS:-1}" SOCGEN_XELAB_THREADS=2 FPGA_PART="$part" \
    bash "$repo_root/sim/xsim/common/run_with_memory_guard.sh" bash "$0" "$generated" "$out"
fi

if [[ -n $policy ]]; then
  policy=$(realpath "$policy")
  [[ -f $policy && $policy == "$repo_root"/* ]] || {
    echo 'SOCGEN_CDC_POLICY must name a repository policy file' >&2
    exit 2
  }
  # Bind the review to the actual inputs, even if the originals change later.
  cp "$policy" "$out/policy.yaml"
  cp "$repo_root/tools/socgen/artifacts/validate_cdc_report.py" "$out/reviewer.py"
fi

"$PYTHON" "$repo_root/tools/socgen/socgen.py" verify --out "$generated" >"$out/verify.log"
contract="$generated/generated/simulation_contract.yaml"
mapfile -t metadata < <("$PYTHON" -c '
import sys,yaml
c=yaml.safe_load(open(sys.argv[1]))
print(c["design"]["top_module"])
print(len(c["clocks"]))
' "$contract")
[[ ${#metadata[@]} == 2 ]] || { echo 'generated CDC metadata is incomplete' >&2; exit 2; }
top=${metadata[0]}
clock_count=${metadata[1]}
source_filelist="$generated/design.f"
filelist_kind=design
if [[ -f "$generated/synthesis.f" ]]; then
  source_filelist="$generated/synthesis.f"
  filelist_kind=synthesis
fi
filelist="$out/design.absolute.f"
"$PYTHON" "$repo_root/tools/socgen/artifacts/materialize_filelist.py" "$source_filelist" "$generated" >"$filelist"
clock_xdc="$out/generated_clocks.xdc"
"$PYTHON" -c '
import sys,yaml
clocks=yaml.safe_load(open(sys.argv[1]))["clocks"]
with open(sys.argv[2],"w") as out:
    for clock in clocks:
        print("create_clock -name socgen_{domain} -period {period_ns} [get_ports {{{port}}}]".format(**clock),file=out)
    if len(clocks)>1:
        print("set_clock_groups -asynchronous",*["-group [get_clocks socgen_{domain}]".format(**c) for c in clocks],file=out)
' "$contract" "$clock_xdc"

(
  cd "$out"
  SOCGEN_EXPECTED_RESET_SYNC_MIN="$clock_count" SOCGEN_XELAB_THREADS=2 \
  vivado -mode batch -source "$repo_root/tools/socgen/backends/generated_project_cdc_vivado.tcl" \
    -journal "$out/vivado.jou" -log "$out/vivado.log" \
    -tclargs "$filelist" "$top" "$part" "$clock_xdc" "$out" >"$out/console.log" 2>&1
)
grep -q '^SOCGEN_GENERATED_PROJECT_CDC_COLLECT_PASS ' "$out/console.log"
review_status=NOT_REVIEWED
status=COLLECT_PASS
if [[ -n $policy ]]; then
  if ! "$PYTHON" "$out/reviewer.py" "$out/cdc.rpt" "$out/policy.yaml" >"$out/review.log" 2>&1; then
    tail -n 40 "$out/review.log" >&2
    exit 1
  fi
  review_status=PASS
  status=REVIEW_PASS
fi
sha256sum "$generated/lock.yaml" "$contract" "$filelist" "$clock_xdc" \
  "$out/blackboxes.rpt" "$out/cdc.rpt" "$out/timing.rpt" "$out/drc.rpt" \
  "$out/generated_project_cdc.dcp" \
  >"$out/artifacts.sha256"
if [[ -n $policy ]]; then
  sha256sum "$out/policy.yaml" "$out/review.log" "$out/reviewer.py" >>"$out/artifacts.sha256"
fi
printf 'field\tvalue\nstatus\t%s\nreview\t%s\nthreads\t2\nfilelist_kind\t%s\n' \
  "$status" "$review_status" "$filelist_kind" >"$out/run_result.tsv"
printf 'SOCGEN_GENERATED_PROJECT_CDC_%s top=%s review=%s filelist=%s out=%s\n' \
  "$status" "$top" "$review_status" "$filelist_kind" "$out"
