#!/usr/bin/env bash
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)
generated=${1:?usage: run_generated_project.sh GENERATED WORK SIMULATOR ACTION [SEED]}
work=${2:?usage: run_generated_project.sh GENERATED WORK SIMULATOR ACTION [SEED]}
simulator=${3:?usage: run_generated_project.sh GENERATED WORK SIMULATOR ACTION [SEED]}
action=${4:?usage: run_generated_project.sh GENERATED WORK SIMULATOR ACTION [SEED]}
seed_override=${5:-}
jobs=${SOCGEN_PROJECT_BOOT_JOBS:-2}
threads=${SOCGEN_XELAB_THREADS:-2}
cache_enabled=${SOCGEN_COMPILE_CACHE:-1}
simulation_timeout=${SOCGEN_SIM_TIMEOUT_SECONDS:-600}
cache_root=${SOCGEN_CACHE_ROOT:-"$repo_root/build/socgen/cache"}
verilator_waivers="$repo_root/tools/socgen/backends/verilator_waivers.vlt"
if [[ -f "$repo_root/soc/verilator.vlt" ]]; then
  verilator_waivers="$repo_root/soc/verilator.vlt"
fi
verilator_external_waiver_generator="$repo_root/tools/socgen/backends/generate_verilator_external_waivers.rb"

reject_unsafe_work_path() {
  local candidate=$1
  local generated_path=$2
  local build_root
  build_root=$(realpath -m "$repo_root/build")

  [[ $candidate == "$build_root"/* && $candidate != "$build_root" ]] || {
    echo "unsafe simulation work directory: $candidate must be below $build_root" >&2
    exit 2
  }
  if [[ $candidate == "$generated_path" || $candidate == "$generated_path"/* ||
        $generated_path == "$candidate"/* ]]; then
    echo "unsafe simulation work directory overlaps generated output: $candidate" >&2
    exit 2
  fi
}

[[ $simulator == verilator || $simulator == xsim ]] || { echo 'simulator must be verilator or xsim' >&2; exit 2; }
[[ $action == build || $action == run || $action == all ]] || { echo 'action must be build, run, or all' >&2; exit 2; }
[[ $jobs =~ ^[1-9][0-9]*$ && $jobs -le 16 ]] || { echo 'SOCGEN_PROJECT_BOOT_JOBS must be 1..16' >&2; exit 2; }
[[ $threads == 2 ]] || { echo 'SOCGEN_XELAB_THREADS must be exactly 2' >&2; exit 2; }
[[ $cache_enabled == 0 || $cache_enabled == 1 ]] || { echo 'SOCGEN_COMPILE_CACHE must be 0 or 1' >&2; exit 2; }

generated=$(realpath "$generated")
work=$(realpath -m "$work")
reject_unsafe_work_path "$work" "$generated"

mkdir -p "$(dirname "$work")"
if [[ ${SOCGEN_MEMORY_GUARD_ACTIVE:-0} != 1 ]]; then
  exec env PROJECT_MEMORY_LIMIT_GIB="${PROJECT_MEMORY_LIMIT_GIB:-512}" \
    HOST_MEMORY_SOFT_PERCENT="${HOST_MEMORY_SOFT_PERCENT:-60}" \
    HOST_MEMORY_HARD_PERCENT="${HOST_MEMORY_HARD_PERCENT:-65}" \
    SOCGEN_XELAB_THREADS=2 bash "$repo_root/sim/xsim/common/run_with_memory_guard.sh" bash "$0" "$@"
fi

work_parent=$(cd "$(dirname "$work")" && pwd)
work="$work_parent/$(basename "$work")"
# shellcheck source=compile_cache.sh
source "$repo_root/tools/socgen/runtime/compile_cache.sh"
finish_runner() {
  local status=$? result_tmp
  socgen_cache_release || { (( status != 0 )) || status=1; }
  if (( status != 0 )) && [[ $action != build ]]; then
    rm -f "$work/PASS"
    result_tmp=$(mktemp "$work/.result.XXXXXX")
    printf 'field\tvalue\nstatus\tFAIL\naction\t%s\nsimulator\t%s\nseed\t%s\nexit_code\t%s\n' \
      "$action" "$simulator" "${seed:-${seed_override:-unknown}}" "$status" >"$result_tmp"
    mv "$result_tmp" "$work/result.tsv"
  fi
  exit "$status"
}
mkdir -p "$work"
if [[ $action != run && ! -f $work/.socgen-project ]]; then
  printf '%s\n' "$simulator" "$generated" >"$work/.socgen-project"
fi
# Invalidate the previous attempt before contract/receipt validation can fail.
rm -f "$work/PASS" "$work/result.tsv" "$work/run.log" "$work/runtime_plusargs.txt"
trap finish_runner EXIT
ruby "$repo_root/tools/socgen/socgen.rb" verify --out "$generated"
ruby "$repo_root/tools/socgen/artifacts/validate_simulation_contract.rb" "$generated" >/dev/null
simulation_contract="$generated/generated/simulation_contract.yaml"
mapfile -t contract < <(ruby -ryaml -e '
  c = YAML.safe_load(File.read(ARGV.fetch(0)), permitted_classes: [], aliases: false)
  simulator = ARGV.fetch(1)
  puts c.fetch("config")
  puts c.dig("design", "simulation_top_module")
  puts c.dig("firmware", "memory_define")
  puts c.dig("design", "filelists", simulator)
  puts c.dig("result", "pass_marker")
  puts c.dig("run", "seed")
  puts c.dig("run", "timeout_cycles")
  puts c.dig("run", "mode")
  puts c.fetch("master_expectations").length
  puts c.fetch("clocks").length
' "$simulation_contract" "$simulator")
[[ ${#contract[@]} == 10 ]] || { echo 'invalid simulation contract field count' >&2; exit 2; }
config=${contract[0]}
top=${contract[1]}
memory_define=${contract[2]}
source_filelist="$generated/${contract[3]}"
pass_marker=${contract[4]}
seed=${seed_override:-${contract[5]}}
timeout_cycles=${contract[6]}
[[ $simulation_timeout =~ ^[1-9][0-9]*$ && ${#simulation_timeout} -le 5 && $simulation_timeout -le 86400 ]] || {
  echo 'SOCGEN_SIM_TIMEOUT_SECONDS must be 1..86400' >&2; exit 2;
}
simulation_mode=${contract[7]}
master_count=${contract[8]}
clock_count=${contract[9]}
firmware_required=1
if [[ $simulation_mode == external_axi ]]; then
  firmware_required=0
fi
[[ $seed =~ ^[0-9]+$ && $seed -le 4294967295 ]] || { echo 'seed must fit 32 bits' >&2; exit 2; }
random_wait_enable=${SOCGEN_RANDOM_WAIT_ENABLE:-0}
random_wait_seed=${SOCGEN_RANDOM_WAIT_SEED:-$seed}
random_wait_mode=${SOCGEN_RANDOM_WAIT_MODE:-0}
runtime_reset_at_cycle=${SOCGEN_RUNTIME_RESET_AT_CYCLE:-0}
runtime_reset_hold_cycles=${SOCGEN_RUNTIME_RESET_HOLD_CYCLES:-0}
runtime_reset_trigger=${SOCGEN_RUNTIME_RESET_TRIGGER:-0}
runtime_reset_trigger_timeout_cycles=${SOCGEN_RUNTIME_RESET_TRIGGER_TIMEOUT_CYCLES:-100000}
clock_overrides=${SOCGEN_CLOCK_OVERRIDES:-}
apb_wait_cycles=${SOCGEN_APB_WAIT_CYCLES:-0}
[[ $random_wait_enable == 0 || $random_wait_enable == 1 ]] || {
  echo 'SOCGEN_RANDOM_WAIT_ENABLE must be 0 or 1' >&2; exit 2;
}
[[ $random_wait_seed =~ ^[0-9]+$ && $random_wait_seed -le 4294967295 ]] || {
  echo 'SOCGEN_RANDOM_WAIT_SEED must fit 32 bits' >&2; exit 2;
}
[[ $random_wait_mode =~ ^[0-3]$ ]] || { echo 'SOCGEN_RANDOM_WAIT_MODE must be 0..3' >&2; exit 2; }
[[ $runtime_reset_at_cycle =~ ^[0-9]+$ && $runtime_reset_at_cycle -le 4294967295 ]] || {
  echo 'SOCGEN_RUNTIME_RESET_AT_CYCLE must fit 32 bits' >&2; exit 2;
}
[[ $runtime_reset_hold_cycles =~ ^[0-9]+$ && $runtime_reset_hold_cycles -le 4294967295 ]] || {
  echo 'SOCGEN_RUNTIME_RESET_HOLD_CYCLES must fit 32 bits' >&2; exit 2;
}
if [[ $runtime_reset_at_cycle == 0 && $runtime_reset_hold_cycles != 0 ]] ||
   [[ $runtime_reset_at_cycle != 0 && $runtime_reset_hold_cycles == 0 ]]; then
  echo 'runtime reset requires both SOCGEN_RUNTIME_RESET_AT_CYCLE and SOCGEN_RUNTIME_RESET_HOLD_CYCLES' >&2
  exit 2
fi
[[ $runtime_reset_trigger =~ ^[0-5]$ ]] || {
  echo 'SOCGEN_RUNTIME_RESET_TRIGGER must be 0..5' >&2; exit 2;
}
[[ $runtime_reset_trigger_timeout_cycles =~ ^[1-9][0-9]*$ &&
   $runtime_reset_trigger_timeout_cycles -le 4294967295 ]] || {
  echo 'SOCGEN_RUNTIME_RESET_TRIGGER_TIMEOUT_CYCLES must be 1..4294967295' >&2; exit 2;
}
if [[ $runtime_reset_trigger != 0 && $runtime_reset_at_cycle == 0 ]]; then
  echo 'SOCGEN_RUNTIME_RESET_TRIGGER requires a runtime reset cycle/hold request' >&2
  exit 2
fi
if [[ $simulation_mode == external_axi && $runtime_reset_at_cycle != 0 ]]; then
  echo 'runtime reset is not supported by the external_axi driver' >&2
  exit 2
fi
[[ $apb_wait_cycles =~ ^[0-9]+$ && $apb_wait_cycles -le 256 ]] || {
  echo 'SOCGEN_APB_WAIT_CYCLES must be 0..256' >&2; exit 2;
}
if [[ $apb_wait_cycles != 0 && $runtime_reset_trigger != 5 ]]; then
  echo 'SOCGEN_APB_WAIT_CYCLES requires SOCGEN_RUNTIME_RESET_TRIGGER=5' >&2
  exit 2
fi

runtime_plusargs=(
  "+SOCGEN_RANDOM_WAIT=$random_wait_enable"
  "+SOCGEN_RANDOM_WAIT_SEED=$random_wait_seed"
  "+SOCGEN_RANDOM_WAIT_MODE=$random_wait_mode"
  "+SOCGEN_RUNTIME_RESET_AT_CYCLE=$runtime_reset_at_cycle"
  "+SOCGEN_RUNTIME_RESET_HOLD_CYCLES=$runtime_reset_hold_cycles"
  "+SOCGEN_RUNTIME_RESET_TRIGGER=$runtime_reset_trigger"
  "+SOCGEN_RUNTIME_RESET_TRIGGER_TIMEOUT_CYCLES=$runtime_reset_trigger_timeout_cycles"
  "+SOCGEN_APB_WAIT_CYCLES=$apb_wait_cycles"
)
if [[ -n $clock_overrides ]]; then
  IFS=',' read -r -a clock_override_entries <<<"$clock_overrides"
  declare -A seen_clock_overrides=()
  for override in "${clock_override_entries[@]}"; do
    [[ $override =~ ^([0-9]+):([0-9]+):([0-9]+)$ ]] || {
      echo 'SOCGEN_CLOCK_OVERRIDES must be comma-separated index:period_ns:phase_ns entries' >&2
      exit 2
    }
    index=${BASH_REMATCH[1]}
    period=${BASH_REMATCH[2]}
    phase=${BASH_REMATCH[3]}
    (( index < clock_count )) || { echo "clock override index is outside contract: $override" >&2; exit 2; }
    (( period >= 2 && period % 2 == 0 && phase < period )) || {
      echo "invalid clock override period/phase: $override" >&2; exit 2;
    }
    [[ -z ${seen_clock_overrides[$index]:-} ]] || {
      echo "duplicate clock override index: $index" >&2; exit 2;
    }
    seen_clock_overrides[$index]=1
    runtime_plusargs+=("+SOCGEN_CLOCK_${index}_PERIOD_NS=${period}")
    runtime_plusargs+=("+SOCGEN_CLOCK_${index}_PHASE_NS=${phase}")
  done
fi
if [[ -n ${SOCGEN_MASTER_MIN_ACCEPTED_OVERRIDES:-} ]]; then
  IFS=',' read -r -a master_threshold_overrides <<<"$SOCGEN_MASTER_MIN_ACCEPTED_OVERRIDES"
  for override in "${master_threshold_overrides[@]}"; do
    [[ $override =~ ^([0-9]+)=([0-9]+)$ ]] || {
      echo 'SOCGEN_MASTER_MIN_ACCEPTED_OVERRIDES must be comma-separated index=value pairs' >&2
      exit 2
    }
    index=${BASH_REMATCH[1]}
    value=${BASH_REMATCH[2]}
    (( index < master_count && value <= 4294967295 )) || {
      echo "invalid master accepted threshold override: $override" >&2
      exit 2
    }
    runtime_plusargs+=("+SOCGEN_MIN_ACCEPTED_${index}=${value}")
  done
fi

sha256_file() {
  sha256sum "$1" | awk '{print $1}'
}

simulator_version() {
  local output
  if [[ $simulator == verilator ]]; then
    output=$(verilator --version)
  else
    output=$(vivado -version)
  fi
  printf '%s' "${output%%$'\n'*}"
}

firmware_compiler_version() {
  local compiler
  if [[ -n ${CC:-} ]]; then
    compiler=$CC
  elif command -v riscv-none-elf-gcc >/dev/null 2>&1; then
    compiler=riscv-none-elf-gcc
  else
    compiler=riscv64-unknown-elf-gcc
  fi
  command -v "$compiler" >/dev/null 2>&1 || {
    echo "firmware compiler not found: $compiler" >&2
    return 2
  }
  "$compiler" --version | head -n 1
}

firmware_cache_key() {
  ruby "$repo_root/tools/socgen/lib/artifacts/firmware_cache_key.rb" \
    "$generated" "$repo_root" "$(firmware_compiler_version)"
}

compile_contract_sha256() {
  local tcl_hash=none
  if [[ $simulator == xsim ]]; then
    tcl_hash=$(sha256_file "$repo_root/sim/xsim/generated/run_socgen_project_boot_xsim.tcl")
  fi
  printf '%s\0' \
    "schema=1" "simulator=$simulator" "top=$top" "memory_define=$memory_define" \
    "simulation_mode=$simulation_mode" \
    "runner=$(sha256_file "$repo_root/tools/socgen/runtime/run_generated_project.sh")" \
    "cache_helper=$(sha256_file "$repo_root/tools/socgen/runtime/compile_cache.sh")" \
    "materializer_cli=$(sha256_file "$repo_root/tools/socgen/artifacts/materialize_filelist.rb")" \
    "materializer=$(sha256_file "$repo_root/tools/socgen/lib/artifacts/filelist_materializer.rb")" \
    "contract_validator=$(sha256_file "$repo_root/tools/socgen/artifacts/validate_simulation_contract.rb")" \
    "verilator_waivers=$(sha256_file "$verilator_waivers")" \
    "verilator_external_waiver_generator=$(sha256_file "$verilator_external_waiver_generator")" \
    "xsim_tcl=$tcl_hash" | sha256sum | awk '{print $1}'
}

# Keep the full lock in the receipt. The compiled model reads firmware at
# runtime, so cache the model independently of the software image.
compile_inputs() {
  local filelist=$1
  filelist_hash=$(sha256_file "$filelist")
  sources_hash=$(ruby -rdigest -e '
    digest = Digest::SHA256.new
    # The verified manifest covers indirect inputs, including RTL headers.
    File.foreach(ARGV.fetch(1)) do |line|
      path = line.chomp.split("  ", 2).last
      next if %w[project.yaml allocation_lock.yaml].include?(path)
      next if path.start_with?("software/") && path.match?(/\.(?:c|h|S|s|ld|ldh)$/)
      digest.update(line)
    end
    File.foreach(ARGV.fetch(0), chomp: true) do |line|
      path = line.strip
      next if path.empty? || path.start_with?("+", "-")
      digest.update(path); digest.update("\0")
      digest.update(Digest::SHA256.file(path).hexdigest); digest.update("\0")
    end
    puts digest.hexdigest
  ' "$filelist" "$generated/source_manifest.sha256")
  contract_hash=$(compile_contract_sha256)
  cache_key=$(printf '%s\0' "schema=3" "simulator=$simulator" "version=$tool_version" \
    "filelist=$filelist_hash" "sources=$sources_hash" "contract=$contract_hash" |
    sha256sum | awk '{print $1}')
}

receipt_field() {
  awk -F '\t' -v field="$1" '$1==field {print $2}' "$work/build_result.tsv"
}

check_receipt() {
  local field=$1
  local actual=$2
  local expected
  expected=$(receipt_field "$field")
  [[ -n $expected && $expected == "$actual" ]] || {
    echo "SOCGEN-E610 simulation build receipt mismatch field=$field expected=${expected:-missing} actual=$actual. Run make soc-build." >&2
    exit 2
  }
}

build_project() {
  rm -rf "$work"
  mkdir -p "$work"
  printf '%s\n' "$simulator" "$generated" >"$work/.socgen-project"
  local firmware_key firmware_entry firmware_status firmware_payload
  firmware_key=none
  firmware_status=NOT_REQUIRED
  mkdir -p "$work/firmware"
  if [[ $firmware_required == 1 ]]; then
    firmware_key=$(firmware_cache_key)
    firmware_entry="$cache_root/firmware/$firmware_key"
    firmware_status=DISABLED
    if [[ $cache_enabled == 1 ]]; then
      socgen_cache_acquire "$firmware_entry" "$work/firmware"
      firmware_status=$socgen_cache_status
      if [[ $firmware_status == HIT ]]; then
        printf 'SOCGEN_FIRMWARE_CACHE_HIT key=%s\n' "$firmware_key" >"$work/firmware.log"
      fi
    fi
    if [[ $firmware_status != HIT ]]; then
      bash "$repo_root/tools/socgen/runtime/build_project_firmware.sh" "$generated" "$work/firmware" \
        >"$work/firmware.log" 2>&1
      if [[ $cache_enabled == 1 ]]; then
        firmware_payload="$work/firmware_cache_payload"
        mkdir -p "$firmware_payload"
        cp -a "$work/firmware/." "$firmware_payload/"
        metadata=$(printf '{"kind":"firmware","key":"%s","compiler":%s}' \
          "$firmware_key" "$(ruby -rjson -e 'puts ARGV.fetch(0).to_json' "$(firmware_compiler_version)")")
        ruby "$repo_root/tools/socgen/lib/artifacts/compile_cache.rb" publish \
          "$firmware_payload" "$firmware_entry" "$metadata"
        rm -rf "$firmware_payload"
        socgen_cache_release
      fi
    fi
  else
    : >"$work/firmware/firmware.mem"
    printf 'SOCGEN_FIRMWARE_NOT_REQUIRED simulation_mode=%s\n' "$simulation_mode" >"$work/firmware.log"
  fi
  filelist="$work/${simulator}.absolute.f"
  ruby "$repo_root/tools/socgen/artifacts/materialize_filelist.rb" "$source_filelist" "$generated" >"$filelist"
  external_waivers="$work/verilator_external_waivers.vlt"
  ruby "$verilator_external_waiver_generator" "$filelist" "$external_waivers" \
    >"$work/verilator_external_waivers.log"
  firmware_mem="$work/firmware/firmware.mem"
  firmware_define="-D${memory_define}=\"firmware/firmware.mem\""
  compile_inputs "$filelist"
  cache_entry="$cache_root/$simulator/$cache_key"
  cache_status=DISABLED
  if [[ $simulator == verilator ]]; then
    verilator_timing_args=(--sv --timing --timescale 1ns/1ps)
    if verilator --help 2>&1 | grep -q -- '--no-sched-zero-delay'; then
      verilator_timing_args+=(--no-sched-zero-delay)
    fi
    args=(
      "${verilator_timing_args[@]}" --Wall -Wno-EOFNEWLINE \
      "$verilator_waivers" "$external_waivers" "$firmware_define"
      -f "$filelist" --top-module "$top"
    )
    if [[ $cache_enabled == 1 ]]; then
      socgen_cache_acquire "$cache_entry" "$work"
      cache_status=$socgen_cache_status
    fi
    if [[ $cache_status != HIT ]]; then
      verilator --lint-only "${args[@]}" >"$work/lint.log" 2>&1
      : >"$work/build.log"
      build_ok=0
      for attempt in 1 2 3; do
        attempt_log="$work/build.attempt${attempt}.log"
        rm -rf "$work/obj"
        if verilator --binary -j "$jobs" --threads 2 --Mdir "$work/obj" "${args[@]}" >"$attempt_log" 2>&1; then
          cat "$attempt_log" >>"$work/build.log"
          build_ok=1
          break
        fi
        cat "$attempt_log" >>"$work/build.log"
        if ! rg -q 'Internal Error|V3TSP|Verilator internal fault' "$attempt_log" || [[ $attempt == 3 ]]; then
          echo "Verilator build failed without a retryable internal error (attempt=$attempt)" >&2
          return 1
        fi
        printf 'SOCGEN_GENERATED_PROJECT_RETRY simulator=verilator reason=internal_error attempt=%d\n' "$attempt" \
          | tee -a "$work/build.log"
      done
      [[ $build_ok == 1 ]] || return 1
      if [[ $cache_enabled == 1 && $cache_status != HIT ]]; then
        payload="$work/cache_payload"
        mkdir -p "$payload"
        cp -a "$work/obj" "$payload/obj"
        cp "$work/lint.log" "$work/build.log" "$payload/"
        metadata=$(printf '{"simulator":"verilator","key":"%s","threads":2}' "$cache_key")
        ruby "$repo_root/tools/socgen/lib/artifacts/compile_cache.rb" publish "$payload" "$cache_entry" "$metadata"
        rm -rf "$payload"
        socgen_cache_release
      fi
    fi
  else
    cache_status=DISABLED
    if [[ $cache_enabled == 1 ]]; then
      socgen_cache_acquire "$cache_entry" "$work"
      cache_status=$socgen_cache_status
    fi
    if [[ $cache_status != HIT ]]; then
      run_xsim build "$filelist" "$firmware_mem"
      if [[ $cache_enabled == 1 ]]; then
        payload="$work/cache_payload"
        mkdir -p "$payload"
        cp -a "$work/xsim.dir" "$payload/xsim.dir"
        for artifact in xvlog.pb xelab.pb xvlog.log xelab.log; do
          [[ ! -f $work/$artifact ]] || cp "$work/$artifact" "$payload/$artifact"
        done
        metadata=$(printf '{"simulator":"xsim","key":"%s","threads":2}' "$cache_key")
        ruby "$repo_root/tools/socgen/lib/artifacts/compile_cache.rb" publish "$payload" "$cache_entry" "$metadata"
        rm -rf "$payload"
        socgen_cache_release
      fi
    fi
  fi
  {
    printf 'field\tvalue\n'
    printf 'status\tPASS\n'
    printf 'config\t%s\n' "$config"
    printf 'simulator\t%s\n' "$simulator"
    printf 'simulator_version\t%s\n' "$tool_version"
    printf 'top\t%s\n' "$top"
    printf 'memory_define\t%s\n' "$memory_define"
    printf 'simulation_mode\t%s\n' "$simulation_mode"
    printf 'simulation_contract_sha256\t%s\n' "$simulation_hash"
    printf 'generated_lock_sha256\t%s\n' "$lock_hash"
    if [[ $firmware_required == 1 ]]; then
      printf 'firmware_elf_sha256\t%s\n' "$(sha256_file "$work/firmware/firmware.elf")"
    else
      printf 'firmware_elf_sha256\tnone\n'
    fi
    printf 'firmware_mem_sha256\t%s\n' "$(sha256_file "$work/firmware/firmware.mem")"
    printf 'firmware_cache_key\t%s\n' "$firmware_key"
    printf 'firmware_cache_status\t%s\n' "$firmware_status"
    printf 'filelist_sha256\t%s\n' "$filelist_hash"
    printf 'compile_sources_sha256\t%s\n' "$sources_hash"
    printf 'compile_contract_sha256\t%s\n' "$contract_hash"
    printf 'compile_cache_key\t%s\n' "$cache_key"
    printf 'compile_cache_status\t%s\n' "$cache_status"
  } >"$work/build_result.tsv"
  printf 'PASS\n' >"$work/BUILD_PASS"
}

verify_build() {
  [[ -f $work/BUILD_PASS && -f $work/build_result.tsv ]] || { echo 'simulation build is missing' >&2; exit 2; }
  [[ -f $work/${simulator}.absolute.f && -f $work/firmware/firmware.mem ]] || {
    echo 'simulation build artifacts are incomplete' >&2; exit 2;
  }
  if [[ $firmware_required == 1 && ! -f $work/firmware/firmware.elf ]]; then
    echo 'simulation build firmware ELF is missing' >&2
    exit 2
  fi
  check_receipt status PASS
  check_receipt config "$config"
  check_receipt simulator "$simulator"
  check_receipt simulator_version "$tool_version"
  check_receipt top "$top"
  check_receipt memory_define "$memory_define"
  check_receipt simulation_mode "$simulation_mode"
  check_receipt simulation_contract_sha256 "$simulation_hash"
  check_receipt generated_lock_sha256 "$lock_hash"
  if [[ $firmware_required == 1 ]]; then
    check_receipt firmware_elf_sha256 "$(sha256_file "$work/firmware/firmware.elf")"
  else
    check_receipt firmware_elf_sha256 none
  fi
  check_receipt firmware_mem_sha256 "$(sha256_file "$work/firmware/firmware.mem")"
  if [[ $firmware_required == 1 ]]; then
    check_receipt firmware_cache_key "$(firmware_cache_key)"
  else
    check_receipt firmware_cache_key none
  fi
  compile_inputs "$work/${simulator}.absolute.f"
  check_receipt filelist_sha256 "$filelist_hash"
  check_receipt compile_sources_sha256 "$sources_hash"
  check_receipt compile_contract_sha256 "$contract_hash"
  check_receipt compile_cache_key "$cache_key"
  local model="$work/obj/V$top"
  if [[ $simulator == xsim ]]; then model="$work/xsim.dir/${config}_project_boot_sim/axsim"; fi
  [[ -x $model ]] || { echo "Missing simulation model: $model. Run make soc-build." >&2; exit 2; }
}

run_xsim() {
  local xsim_action=$1
  local filelist=$2
  local firmware=$3
  local snapshot="${config}_project_boot_sim"
  local timeout_command=()
  if [[ $xsim_action == run ]]; then
    timeout_command=(timeout --signal=TERM --kill-after=10s "${simulation_timeout}s")
  fi
  (cd "$work" && SOCGEN_PROJECT_BOOT_XSIM_OUT="$work" \
  SOCGEN_PROJECT_BOOT_XSIM_FILELIST="$filelist" \
  SOCGEN_PROJECT_BOOT_XSIM_FIRMWARE="$firmware" \
  SOCGEN_PROJECT_BOOT_XSIM_TOP="$top" \
  SOCGEN_PROJECT_BOOT_XSIM_SNAPSHOT="$snapshot" \
  SOCGEN_PROJECT_BOOT_XSIM_PASS_MARKER="$pass_marker" \
  SOCGEN_PROJECT_BOOT_XSIM_MEMORY_DEFINE="$memory_define" \
  SOCGEN_PROJECT_BOOT_XSIM_PLUSARGS="$work/runtime_plusargs.txt" \
  SOCGEN_PROJECT_BOOT_XSIM_ACTION="$xsim_action" \
  SOCGEN_XELAB_THREADS="$threads" "${timeout_command[@]}" vivado -mode batch \
    -source "$repo_root/sim/xsim/generated/run_socgen_project_boot_xsim.tcl" \
    -journal "$work/vivado_${xsim_action}.jou" -log "$work/vivado_${xsim_action}.log" \
    >"$work/console_${xsim_action}.log" 2>&1)
}

run_project() {
  # Both backends consume exactly the same validated runtime arguments.
  printf '%s\n' "+SOCGEN_SEED=$seed" "${runtime_plusargs[@]}" >"$work/runtime_plusargs.txt"
  if [[ $simulator == verilator ]]; then
    (cd "$work" && timeout --signal=TERM --kill-after=10s "${simulation_timeout}s" "obj/V${top}" \
      "+SOCGEN_SEED=$seed" "${runtime_plusargs[@]}" >"run.log" 2>&1)
  else
    run_xsim run "$work/${simulator}.absolute.f" "$work/firmware/firmware.mem"
  fi
  marker=$(grep -F "$pass_marker" "$work/run.log" | tail -1) || {
    echo "project boot PASS marker missing (timeout_cycles=$timeout_cycles)" >&2; return 1;
  }
  [[ -n $marker ]] || { echo "project boot PASS marker missing (timeout_cycles=$timeout_cycles)" >&2; exit 1; }
  {
    printf 'field\tvalue\n'
    printf 'status\tPASS\n'
    printf 'marker\t%s\n' "$marker"
    printf 'simulator\t%s\n' "$simulator"
    printf 'simulator_version\t%s\n' "$tool_version"
    printf 'seed\t%s\n' "$seed"
    printf 'random_wait_enable\t%s\n' "$random_wait_enable"
    printf 'random_wait_seed\t%s\n' "$random_wait_seed"
    printf 'random_wait_mode\t%s\n' "$random_wait_mode"
    printf 'runtime_reset_at_cycle\t%s\n' "$runtime_reset_at_cycle"
    printf 'runtime_reset_hold_cycles\t%s\n' "$runtime_reset_hold_cycles"
    printf 'runtime_reset_trigger\t%s\n' "$runtime_reset_trigger"
    printf 'runtime_reset_trigger_timeout_cycles\t%s\n' "$runtime_reset_trigger_timeout_cycles"
    printf 'apb_wait_cycles\t%s\n' "$apb_wait_cycles"
    printf 'clock_overrides\t%s\n' "$clock_overrides"
    printf 'master_min_accepted_overrides\t%s\n' "${SOCGEN_MASTER_MIN_ACCEPTED_OVERRIDES:-}"
    printf 'simulation_mode\t%s\n' "$simulation_mode"
    printf 'simulation_contract_sha256\t%s\n' "$simulation_hash"
    printf 'generated_lock_sha256\t%s\n' "$lock_hash"
    if [[ $firmware_required == 1 ]]; then
      printf 'firmware_elf_sha256\t%s\n' "$(sha256_file "$work/firmware/firmware.elf")"
    else
      printf 'firmware_elf_sha256\tnone\n'
    fi
    printf 'firmware_mem_sha256\t%s\n' "$(sha256_file "$work/firmware/firmware.mem")"
    printf 'filelist_sha256\t%s\n' "$filelist_hash"
    printf 'compile_contract_sha256\t%s\n' "$contract_hash"
  } >"$work/result.tmp"
  mv "$work/result.tmp" "$work/result.tsv"
  printf 'PASS\n' >"$work/PASS"
  printf 'SOCGEN_GENERATED_PROJECT_RUN_PASS simulator=%s %s\n' "$simulator" "$marker"
}

tool_version=$(simulator_version)
lock_hash=$(sha256_file "$generated/lock.yaml")
simulation_hash=$(sha256_file "$simulation_contract")
if [[ $action == run ]]; then
  verify_build
elif [[ $cache_enabled == 1 && -f "$work/BUILD_PASS" ]] && (verify_build) >"$work/reuse.log" 2>&1; then
  # Reuse in place. The subshell verified both fields against the inputs.
  filelist_hash=$(receipt_field filelist_sha256)
  contract_hash=$(receipt_field compile_contract_sha256)
  echo "SOCGEN_BUILD_REUSED simulator=$simulator work=$work"
else
  build_project
fi
if [[ $action != build ]]; then run_project; fi
