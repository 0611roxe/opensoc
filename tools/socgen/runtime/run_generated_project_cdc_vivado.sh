#!/usr/bin/env bash
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)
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
  cp "$repo_root/tools/socgen/artifacts/validate_cdc_report.rb" "$out/reviewer.rb"
fi

ruby "$repo_root/tools/socgen/socgen.rb" verify --out "$generated" >"$out/verify.log"
contract="$generated/generated/simulation_contract.yaml"
mapfile -t metadata < <(ruby -ryaml -e '
  contract = YAML.safe_load(File.read(ARGV.fetch(0)), permitted_classes: [], aliases: false)
  puts contract.dig("design", "top_module")
  puts contract.fetch("clocks").length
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
ruby "$repo_root/tools/socgen/artifacts/materialize_filelist.rb" "$source_filelist" "$generated" >"$filelist"
clock_xdc="$out/generated_clocks.xdc"
ruby -ryaml -e '
  contract = YAML.safe_load(File.read(ARGV.fetch(0)), permitted_classes: [], aliases: false)
  clocks = contract.fetch("clocks")
  File.open(ARGV.fetch(1), "w") do |file|
    clocks.each do |clock|
      name = "socgen_#{clock.fetch("domain")}"
      file.puts "create_clock -name #{name} -period #{clock.fetch("period_ns")} [get_ports {#{clock.fetch("port")}}]"
    end
    if clocks.length > 1
      groups = clocks.map { |clock| "-group [get_clocks socgen_#{clock.fetch("domain")}]" }
      file.puts "set_clock_groups -asynchronous #{groups.join(" ")}"
    end
  end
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
  if ! ruby "$out/reviewer.rb" "$out/cdc.rpt" "$out/policy.yaml" >"$out/review.log" 2>&1; then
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
  sha256sum "$out/policy.yaml" "$out/review.log" "$out/reviewer.rb" >>"$out/artifacts.sha256"
fi
printf 'field\tvalue\nstatus\t%s\nreview\t%s\nthreads\t2\nfilelist_kind\t%s\n' \
  "$status" "$review_status" "$filelist_kind" >"$out/run_result.tsv"
printf 'SOCGEN_GENERATED_PROJECT_CDC_%s top=%s review=%s filelist=%s out=%s\n' \
  "$status" "$top" "$review_status" "$filelist_kind" "$out"
