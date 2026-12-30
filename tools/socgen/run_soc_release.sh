#!/usr/bin/env bash
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
project=''
allocation_lock=''
out=''
part=''
artifact_tier=compact
env_file=${SOCGEN_ENV_FILE:-}
toolchain_bin=''
vivado_settings=''
force_clean=0
keep_work=0
skip_vivado=0

usage() {
  cat >&2 <<'EOF'
usage: run_soc_release.sh --project PROJECT.yaml --lock ALLOCATION_LOCK.yaml [--out OUTPUT_DIR]
       [--part FPGA_PART] [--artifact-tier compact|debug|signoff]
       [--env FILE] [--toolchain-bin DIR] [--vivado-settings FILE]
       [--force-clean] [--keep-work] [--skip-vivado]

Default output:
  build/socgen/releases/<project>/<UTC timestamp>

Tool lookup order:
  1. --env / SOCGEN_ENV_FILE
  2. --toolchain-bin / SOCGEN_RISCV_TOOLCHAIN_BIN
  3. --vivado-settings / SOCGEN_VIVADO_SETTINGS
  4. the caller's PATH and standard CC/OBJCOPY/OBJDUMP/READELF variables
EOF
}

while (($#)); do
  case $1 in
    --project) project=${2:?missing value for --project}; shift 2 ;;
    --lock) allocation_lock=${2:?missing value for --lock}; shift 2 ;;
    --out) out=${2:?missing value for --out}; shift 2 ;;
    --part) part=${2:?missing value for --part}; shift 2 ;;
    --artifact-tier) artifact_tier=${2:?missing value for --artifact-tier}; shift 2 ;;
    --env) env_file=${2:?missing value for --env}; shift 2 ;;
    --toolchain-bin) toolchain_bin=${2:?missing value for --toolchain-bin}; shift 2 ;;
    --vivado-settings) vivado_settings=${2:?missing value for --vivado-settings}; shift 2 ;;
    --force-clean) force_clean=1; shift ;;
    --keep-work) keep_work=1; shift ;;
    --skip-vivado) skip_vivado=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown argument: $1" >&2; usage; exit 2 ;;
  esac
done

[[ -n $project ]] || { echo '--project is required' >&2; usage; exit 2; }
[[ -n $allocation_lock ]] || { echo '--lock is required; use the accepted allocation lock from project generation' >&2; usage; exit 2; }
[[ $artifact_tier == compact || $artifact_tier == debug || $artifact_tier == signoff ]] || {
  echo '--artifact-tier must be compact, debug, or signoff' >&2
  exit 2
}

if [[ -n $env_file ]]; then
  env_file=$(realpath "$env_file")
  [[ -f $env_file ]] || { echo "environment file not found: $env_file" >&2; exit 2; }
  # shellcheck disable=SC1090
  source "$env_file"
fi
toolchain_bin=${toolchain_bin:-${SOCGEN_RISCV_TOOLCHAIN_BIN:-}}
vivado_settings=${vivado_settings:-${SOCGEN_VIVADO_SETTINGS:-}}
part=${part:-${FPGA_PART:-xcku5p-ffvb676-2-i}}
if [[ -n $toolchain_bin ]]; then
  toolchain_bin=$(realpath "$toolchain_bin")
  [[ -d $toolchain_bin ]] || { echo "RISC-V toolchain directory not found: $toolchain_bin" >&2; exit 2; }
  export PATH="$toolchain_bin:$PATH"
fi
if ! command -v vivado >/dev/null 2>&1 && [[ -n $vivado_settings ]]; then
  vivado_settings=$(realpath "$vivado_settings")
  [[ -f $vivado_settings ]] || { echo "Vivado settings file not found: $vivado_settings" >&2; exit 2; }
  # shellcheck disable=SC1090
  source "$vivado_settings"
fi

command -v ruby >/dev/null 2>&1 || { echo 'ruby not found on PATH' >&2; exit 2; }
command -v verilator >/dev/null 2>&1 || { echo 'verilator not found on PATH' >&2; exit 2; }
if ! command -v riscv-none-elf-gcc >/dev/null 2>&1 &&
   ! command -v riscv64-unknown-elf-gcc >/dev/null 2>&1 && [[ -z ${CC:-} ]]; then
  echo 'RISC-V compiler not found; set SOCGEN_RISCV_TOOLCHAIN_BIN, --toolchain-bin, or CC' >&2
  exit 2
fi
if (( ! skip_vivado )) && ! command -v vivado >/dev/null 2>&1; then
  echo 'Vivado not found; set SOCGEN_VIVADO_SETTINGS, --vivado-settings, or PATH' >&2
  exit 2
fi

project=$(realpath "$project")
[[ -f $project && $project == "$repo_root"/* ]] || {
  echo "project must be a repository file: $project" >&2
  exit 2
}
project_relative=${project#"$repo_root/"}
allocation_lock=$(realpath "$allocation_lock")
[[ -f $allocation_lock && $allocation_lock == "$repo_root"/* ]] || {
  echo "allocation lock must be an existing repository file: $allocation_lock" >&2
  exit 2
}
project_name=$(basename "$project" .yaml)
project_name=${project_name%.yml}
release_root=$(realpath -m "$repo_root/build/socgen")
if [[ -z $out ]]; then
  out="$release_root/releases/$project_name/$(date -u +%Y%m%dT%H%M%SZ)"
else
  out=$(realpath -m "$out")
fi
[[ $out == "$release_root"/* ]] || {
  echo "output must be a child of $release_root: $out" >&2
  exit 2
}
[[ $project != "$out" && $project != "$out"/* &&
   $allocation_lock != "$out" && $allocation_lock != "$out"/* ]] || {
  echo 'release output must not contain the project or allocation lock' >&2
  exit 2
}

design_out="$out/design"
firmware_out="$out/firmware"
verification_out="$out/verification"
evidence_out="$out/evidence"
archive_out="$out/archive"
work="$release_root/work/${project_name}_$(date -u +%Y%m%dT%H%M%SZ)_$$"
log_dir="$work/logs"

if [[ -e $out ]]; then
  if (( force_clean )); then
    find "$out" -depth -delete
  else
    echo "output already exists; choose a new --out or pass --force-clean: $out" >&2
    exit 2
  fi
fi
[[ ! -e $work ]] || find "$work" -depth -delete
mkdir -p "$log_dir"

cleanup() {
  local status=$?
  if (( status != 0 )) && [[ -d $evidence_out ]]; then
    rm -f "$evidence_out/PASS" "$evidence_out/VERILATOR_PASS" "$evidence_out/VIVADO_COLLECT_PASS"
    printf 'field\tvalue\nstatus\tFAIL\nexit_code\t%s\n' "$status" >"$evidence_out/result.tsv"
  fi
  if (( ! keep_work )); then
    [[ -d $work ]] && find "$work" -depth -delete || true
    [[ -d $release_root/work ]] && rmdir "$release_root/work" 2>/dev/null || true
  fi
  exit "$status"
}
trap cleanup EXIT

run_logged() {
  local log=$1
  shift
  if "$@" >"$log" 2>&1; then
    return 0
  else
    local status=$?
    tail -n 40 "$log" >&2
    return "$status"
  fi
}

copy_if_present() {
  local source=$1
  local destination=$2
  [[ ! -f $source ]] || cp "$source" "$destination"
}

sanitize_text() {
  [[ $# -gt 0 ]] || return 0
  ruby -e '
    repo, work, *files = ARGV
    files.each do |file|
      next unless File.file?(file)
      text = File.binread(file)
      text = text.gsub(work, "${SOCGEN_WORK_ROOT}").gsub(repo, "${SOCGEN_REPO_ROOT}")
      File.binwrite(file, text)
    end
  ' "$repo_root" "$work" "$@"
}

echo "SOCGEN_SOC_RELEASE_START project=$project_relative tier=$artifact_tier out=$out part=$part"

# Publishing consumes an accepted allocation; generate rejects stale inputs.
# Snapshot it without updating the caller's persistent address/IRQ assignments.
cp "$allocation_lock" "$work/allocation_lock.yaml"
printf 'SOCGEN_RELEASE_ALLOCATION_LOCK_ACCEPTED sha256=%s\n' \
  "$(sha256sum "$work/allocation_lock.yaml" | awk '{print $1}')" >"$log_dir/lock.log"
run_logged "$log_dir/generate.log" \
  ruby "$repo_root/tools/socgen/socgen.rb" generate \
  --project "$project" --lock "$work/allocation_lock.yaml" --out "$design_out"
[[ ! -e "$out/design.publish.lock" ]] || find "$out/design.publish.lock" -delete
[[ ! -e "$out.publish.lock" ]] || find "$out.publish.lock" -delete
run_logged "$log_dir/verify.log" \
  ruby "$repo_root/tools/socgen/socgen.rb" verify --out "$design_out"

mkdir -p "$firmware_out/deploy" "$firmware_out/reports" \
  "$verification_out/verilator" "$verification_out/vivado" \
  "$evidence_out/logs" "$evidence_out/manifests"
if [[ $artifact_tier == debug || $artifact_tier == signoff ]]; then
  mkdir -p "$archive_out"
fi

# run_generated_project.sh owns firmware compilation for the simulation build.
# Reusing that result keeps the release flow from compiling the same image twice.
run_logged "$log_dir/verilator.log" env \
  SOCGEN_COMPILE_CACHE=0 SOCGEN_PROJECT_BOOT_JOBS=1 SOCGEN_XELAB_THREADS=2 \
  bash "$repo_root/tools/socgen/runtime/run_generated_project.sh" \
  "$design_out" "$work/verilator" verilator all 1
copy_if_present "$work/verilator/firmware.log" "$log_dir/firmware.log"
for artifact in firmware.elf firmware.mem firmware.bin; do
  copy_if_present "$work/verilator/firmware/$artifact" "$firmware_out/deploy/$artifact"
done
for artifact in firmware_elf_contract.tsv firmware_manifest.tsv project_firmware_manifest.tsv; do
  copy_if_present "$work/verilator/firmware/$artifact" "$firmware_out/reports/$artifact"
done
for artifact in result.tsv build_result.tsv PASS BUILD_PASS; do
  copy_if_present "$work/verilator/$artifact" "$verification_out/verilator/$artifact"
done
copy_if_present "$work/verilator/run.log" "$evidence_out/logs/verilator_run.log"

vivado_status=SKIPPED
vivado_timing=SKIPPED
vivado_timing_wns=NA
vivado_drc=SKIPPED
if (( ! skip_vivado )); then
  run_logged "$log_dir/vivado.log" env \
    FPGA_PART="$part" SOCGEN_XELAB_THREADS=2 \
    bash "$repo_root/tools/socgen/runtime/run_generated_project_cdc_vivado.sh" \
    "$design_out" "$work/vivado"
  vivado_review=$(awk -F '\t' '$1 == "review" { print $2; exit }' "$work/vivado/run_result.tsv")
  case "$vivado_review" in
    PASS) vivado_status=PASS ;;
    NOT_REVIEWED) vivado_status=COLLECT_PASS ;;
    *) echo "unexpected Vivado CDC review status: ${vivado_review:-missing}" >&2; exit 2 ;;
  esac
  for artifact in result.tsv run_result.tsv blackboxes.rpt cdc.rpt timing.rpt drc.rpt generated_clocks.xdc; do
    copy_if_present "$work/vivado/$artifact" "$verification_out/vivado/$artifact"
  done
  if [[ $vivado_status == PASS ]]; then
    for artifact in policy.yaml reviewer.rb review.log; do
      cp "$work/vivado/$artifact" "$verification_out/vivado/$artifact"
    done
  fi
  copy_if_present "$work/vivado/console.log" "$evidence_out/logs/vivado_console.log"
  vivado_timing=$(awk -F '\t' '$1 == "timing_status" { print $2; exit }' \
    "$verification_out/vivado/result.tsv")
  vivado_timing_wns=$(awk -F '\t' '$1 == "timing_wns_ns" { print $2; exit }' \
    "$verification_out/vivado/result.tsv")
  if [[ $vivado_timing != OBSERVED_MET ]]; then
    echo "Vivado timing did not meet the release criterion: status=${vivado_timing:-missing} wns_ns=${vivado_timing_wns:-missing}" >&2
    exit 1
  fi
  vivado_drc_error=$(awk -F '\t' '$1 == "drc_error" { print $2; exit }' \
    "$verification_out/vivado/result.tsv")
  vivado_drc_critical=$(awk -F '\t' '$1 == "drc_critical" { print $2; exit }' \
    "$verification_out/vivado/result.tsv")
  if [[ $vivado_drc_error == 0 && $vivado_drc_critical == 0 ]]; then
    vivado_drc=PASS
  else
    vivado_drc=FAIL
  fi
else
  printf 'SKIPPED\n' >"$verification_out/vivado/SKIPPED"
fi

cp "$log_dir/lock.log" "$evidence_out/logs/lock.log"
cp "$log_dir/generate.log" "$evidence_out/logs/generate.log"
cp "$log_dir/verify.log" "$evidence_out/logs/verify.log"
cp "$log_dir/firmware.log" "$evidence_out/logs/firmware.log"
cp "$log_dir/verilator.log" "$evidence_out/logs/verilator.log"
copy_if_present "$log_dir/vivado.log" "$evidence_out/logs/vivado.log"

if [[ $artifact_tier == debug || $artifact_tier == signoff ]]; then
  if [[ -f $work/verilator/firmware/firmware.elf ]]; then
    tar -C "$work/verilator/firmware" -czf "$archive_out/firmware_debug.tar.gz" firmware.dump firmware.map
  fi
  tar -C "$work/verilator" -czf "$archive_out/verilator_debug.tar.gz" \
    lint.log build.log verilator.absolute.f
  if (( ! skip_vivado )); then
    vivado_debug=()
    for artifact in vivado.log vivado.jou design.absolute.f verify.log; do
      [[ -f "$work/vivado/$artifact" ]] && vivado_debug+=("$artifact")
    done
    (( ${#vivado_debug[@]} == 0 )) || \
      tar -C "$work/vivado" -czf "$archive_out/vivado_debug.tar.gz" "${vivado_debug[@]}"
  fi
fi
if [[ $artifact_tier == signoff && $vivado_status == PASS ]]; then
  mkdir -p "$archive_out/checkpoints"
  cp "$work/vivado/generated_project_cdc.dcp" "$archive_out/checkpoints/"
fi

# Preserve the generator's portable source inventory without duplicating a
# materialized absolute filelist in the release.
ruby -e '
  require "csv"
  require "pathname"
  repo, release, design, manifest, output = ARGV
  CSV.open(output, "w", col_sep: "\t") do |csv|
    csv << %w[origin path sha256]
    File.foreach(manifest, chomp: true) do |line|
      digest, path = line.split(/\s+/, 2)
      next if digest.to_s.empty? || path.to_s.empty?
      design_path = File.join(design, path)
      repo_path = File.join(repo, path)
      if File.file?(design_path)
        relative = Pathname.new(design_path).relative_path_from(Pathname.new(release)).to_s
        csv << ["release", relative, digest]
      elsif File.file?(repo_path)
        csv << ["repository", path, digest]
      else
        abort "source manifest path does not resolve: #{path}"
      end
    end
  end
' "$repo_root" "$out" "$design_out" "$design_out/source_manifest.sha256" \
  "$evidence_out/manifests/source_manifest.tsv"

release_status=PASS
marker=PASS
if [[ $vivado_status == COLLECT_PASS ]]; then
  release_status=VIVADO_COLLECT_PASS
  marker=VIVADO_COLLECT_PASS
elif [[ $vivado_status != PASS ]]; then
  release_status=VERILATOR_PASS
  marker=VERILATOR_PASS
fi
{
  printf 'field\tvalue\n'
  printf 'status\t%s\n' "$release_status"
  printf 'project\t%s\n' "$project_relative"
  printf 'release\t.\n'
  printf 'artifact_tier\t%s\n' "$artifact_tier"
  printf 'top\t%s\n' "$(ruby -ryaml -e 'c=YAML.safe_load(File.read(ARGV.fetch(0)), aliases:false); puts c.dig("design","top_module")' "$design_out/generated/simulation_contract.yaml")"
  printf 'verilator\tPASS\n'
  printf 'vivado_cdc\t%s\n' "$vivado_status"
  printf 'vivado_timing\t%s\n' "$vivado_timing"
  printf 'vivado_timing_wns_ns\t%s\n' "$vivado_timing_wns"
  printf 'vivado_drc\t%s\n' "$vivado_drc"
  printf 'fpga_part\t%s\n' "$part"
  printf 'lock_sha256\t%s\n' "$(sha256sum "$design_out/lock.yaml" | awk '{print $1}')"
  printf 'allocation_lock_sha256\t%s\n' "$(sha256sum "$design_out/allocation_lock.yaml" | awk '{print $1}')"
  printf 'simulation_contract_sha256\t%s\n' "$(sha256sum "$design_out/generated/simulation_contract.yaml" | awk '{print $1}')"
} >"$evidence_out/result.tsv"
printf '%s\n' "$release_status" >"$evidence_out/$marker"

mapfile -d '' text_files < <(find "$evidence_out" "$verification_out" "$firmware_out/reports" \
  -type f \( -name '*.log' -o -name '*.rpt' -o -name '*.tsv' -o -name '*.xdc' \) -print0)
sanitize_text "${text_files[@]}"

if [[ $vivado_status == PASS || $vivado_status == COLLECT_PASS ]]; then
  (
    cd "$out"
    sha256sum \
      design/lock.yaml design/generated/simulation_contract.yaml \
      verification/vivado/blackboxes.rpt verification/vivado/cdc.rpt \
      verification/vivado/timing.rpt verification/vivado/drc.rpt \
      verification/vivado/generated_clocks.xdc \
      verification/vivado/result.tsv verification/vivado/run_result.tsv
    if [[ $vivado_status == PASS ]]; then
      sha256sum verification/vivado/policy.yaml verification/vivado/reviewer.rb verification/vivado/review.log
    fi
  ) >"$verification_out/vivado/artifacts.sha256"
fi

absolute_path_hits=$({ rg -l --fixed-strings "$repo_root" "$design_out" "$firmware_out" \
  "$verification_out" "$evidence_out" 2>/dev/null || true; } | wc -l)
work_path_hits=$({ rg -l --fixed-strings "$work" "$design_out" "$firmware_out" \
  "$verification_out" "$evidence_out" 2>/dev/null || true; } | wc -l)
[[ $absolute_path_hits == 0 && $work_path_hits == 0 ]] || {
  echo "release portability audit failed: repository_paths=$absolute_path_hits work_paths=$work_path_hits" >&2
  exit 2
}
printf 'field\tvalue\nstatus\tPASS\nrepository_absolute_paths\t0\nwork_absolute_paths\t0\n' \
  >"$evidence_out/portability.tsv"

# PASS/VERILATOR_PASS exists before this inventory. The inventory intentionally
# excludes itself because a file cannot contain its own stable digest.
{
  printf 'path\tsize\tsha256\n'
  while IFS= read -r -d '' file; do
    rel=${file#"$out/"}
    [[ $rel != evidence/manifests/artifact_manifest.tsv ]] || continue
    printf '%s\t%s\t%s\n' "$rel" "$(stat -c '%s' "$file")" "$(sha256sum "$file" | awk '{print $1}')"
  done < <(find "$out" -type f -print0 | sort -z)
} >"$evidence_out/manifests/artifact_manifest.tsv"

ruby "$repo_root/tools/socgen/verify_soc_release.rb" --allow-verilator-only "$out" >"$log_dir/release_verify.log" 2>&1 || {
  cat "$log_dir/release_verify.log" >&2
  exit 1
}

if [[ $release_status == PASS ]]; then
  printf 'SOCGEN_SOC_RELEASE_PASS project=%s tier=%s out=%s vivado_cdc=PASS\n' \
    "$project_name" "$artifact_tier" "$out"
else
  printf 'SOCGEN_SOC_RELEASE_%s project=%s tier=%s out=%s vivado_cdc=%s\n' \
    "$release_status" "$project_name" "$artifact_tier" "$out" "$vivado_status"
fi
