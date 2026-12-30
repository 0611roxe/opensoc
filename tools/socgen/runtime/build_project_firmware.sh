#!/usr/bin/env bash
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)
generated_out=${1:?usage: build_project_firmware.sh GENERATED_OUT FIRMWARE_OUT}
firmware_out=${2:?usage: build_project_firmware.sh GENERATED_OUT FIRMWARE_OUT}
# Invalidate success before even archive/contract preflight can fail.
rm -f "$firmware_out/project_firmware_manifest.tsv"
generated_out=$(cd "$generated_out" && pwd)
contract="$generated_out/generated/build_contract.yaml"

[[ -f $contract && -f $generated_out/lock.yaml ]] || {
  echo 'SOCGEN-E610 generated project lacks build_contract.yaml or lock.yaml' >&2
  exit 2
}
ruby "$repo_root/tools/socgen/socgen.rb" verify --out "$generated_out" >/dev/null

mapfile -t values < <(ruby -ryaml -e '
  c = YAML.safe_load(File.read(ARGV.fetch(0)), permitted_classes: [], aliases: false)
  abort "invalid build contract" unless c.is_a?(Hash) && c["schema"] == 1 && c["project_schema"] == 2
  a = c.fetch("artifacts")
  abort "unsafe build artifact contract" unless a == {
    "platform_header" => "socgen_platform.h", "irq_header" => "socgen_irqs.h",
    "linker" => "socgen_linker.ld"
  }
  puts c.fetch("config")
  puts c.fetch("memory_data_width")
  puts c.fetch("xlen")
  puts c.fetch("march")
  puts c.fetch("mabi")
  puts c.fetch("startup")
  puts c.fetch("sources").join(":")
  puts c.fetch("generated_sources", []).join(":")
  puts c.fetch("generated_headers", []).join(":")
  puts c.fetch("headers", []).join(":")
  puts c.fetch("include_dirs", []).join(":")
  printf("0x%x\n", c.fetch("image_base"))
  printf("0x%x\n", c.fetch("image_limit"))
  puts c.fetch("software_profile")
' "$contract")
(( ${#values[@]} == 14 )) || { echo 'SOCGEN-E610 incomplete build contract' >&2; exit 2; }

config=${values[0]}
memory_data_width=${values[1]}
[[ $memory_data_width == 32 || $memory_data_width == 64 ]] || {
  echo "SOCGEN-E610 unsupported firmware memory width: $memory_data_width" >&2
  exit 2
}
xlen=${values[2]}
march=${values[3]}
mabi=${values[4]}
startup="$repo_root/${values[5]}"
IFS=: read -r -a relative_sources <<< "${values[6]}"
sources=()
for source in "${relative_sources[@]}"; do
  [[ $source != /* && $source != *..* ]] || { echo "SOCGEN-E610 unsafe source path: $source" >&2; exit 2; }
  sources+=("$repo_root/$source")
done
generated_sources=()
if [[ -n ${values[7]} ]]; then
  IFS=: read -r -a relative_generated_sources <<< "${values[7]}"
  for source in "${relative_generated_sources[@]}"; do
    [[ $source != /* && $source != *..* && $source != */* ]] || {
      echo "SOCGEN-E610 unsafe generated source path: $source" >&2
      exit 2
    }
    generated_sources+=("$generated_out/generated/$source")
  done
fi
sources+=("${generated_sources[@]}")
source_list=$(IFS=:; echo "${sources[*]}")
generated_headers=()
if [[ -n ${values[8]} ]]; then
  IFS=: read -r -a relative_generated_headers <<< "${values[8]}"
  for header in "${relative_generated_headers[@]}"; do
    [[ $header != /* && $header != *..* && $header != */* ]] || {
      echo "SOCGEN-E610 unsafe generated header path: $header" >&2
      exit 2
    }
    generated_headers+=("$generated_out/generated/$header")
  done
fi
headers=()
if [[ -n ${values[9]} ]]; then
  IFS=: read -r -a relative_headers <<< "${values[9]}"
  for header in "${relative_headers[@]}"; do
    [[ $header != /* && $header != *..* ]] || { echo "SOCGEN-E610 unsafe header path: $header" >&2; exit 2; }
    headers+=("$repo_root/$header")
  done
fi
include_directories=("$generated_out/generated")
if [[ -n ${values[10]} ]]; then
  IFS=: read -r -a relative_include_dirs <<< "${values[10]}"
  for include_dir in "${relative_include_dirs[@]}"; do
    [[ $include_dir != /* && $include_dir != *..* ]] || {
      echo "SOCGEN-E610 unsafe include directory: $include_dir" >&2
      exit 2
    }
    [[ -d $repo_root/$include_dir ]] || { echo "SOCGEN-E610 include directory not found: $include_dir" >&2; exit 2; }
    include_directories+=("$repo_root/$include_dir")
  done
fi
image_base=${values[11]}
image_limit=${values[12]}
software_profile=${values[13]}
dependency_array=(
  "$generated_out/generated/socgen_platform.h"
  "$generated_out/generated/socgen_irqs.h"
  "$contract"
  "${generated_headers[@]}"
  "${headers[@]}"
)
dependencies=$(IFS=:; echo "${dependency_array[*]}")
include_search_path=$(IFS=:; echo "${include_directories[*]}")

# Give assembler .include/.incbin the same working directory as the resolver.
firmware_out=$(realpath -m "$firmware_out")
cd "$repo_root"
SOCGEN_FW_OUT="$firmware_out" \
SOCGEN_FW_STARTUP="$startup" \
SOCGEN_FW_LINKER="$generated_out/generated/socgen_linker.ld" \
SOCGEN_FW_SOURCES="$source_list" \
SOCGEN_FW_DEPENDENCIES="$dependencies" \
SOCGEN_FW_SOURCE_NAME="${config}_project_boot" \
SOCGEN_FW_IMAGE_BASE="$image_base" SOCGEN_FW_IMAGE_LIMIT="$image_limit" \
SOCGEN_FW_INIT_FORMAT="hex${memory_data_width}le" \
SOCGEN_FW_XLEN="$xlen" SOCGEN_FW_MARCH="$march" SOCGEN_FW_MABI="$mabi" \
SOCGEN_FW_CFLAGS= SOCGEN_FW_INCLUDE_DIRS="$include_search_path" \
bash "$repo_root/tools/socgen/runtime/build_riscv_firmware.sh"

trap_handler_address=not_applicable
trap_handler_alignment=not_applicable
trap_handler_hex=$(awk '
  /^[[:xdigit:]]+[[:space:]]+<trap_handler>:/ {
    address = $1
    sub(/:$/, "", address)
    print address
    exit
  }
' "$firmware_out/firmware.dump")
if [[ $software_profile == baremetal_selftest || -n $trap_handler_hex ]]; then
  [[ -n $trap_handler_hex ]] || {
    echo 'SOCGEN-E610 baremetal_selftest firmware lacks trap_handler' >&2
    exit 2
  }
  trap_handler_address=$((16#$trap_handler_hex))
  (( trap_handler_address % 4 == 0 )) || {
    printf 'SOCGEN-E610 trap_handler is not mtvec aligned: address=0x%x required=4\n' \
      "$trap_handler_address" >&2
    exit 2
  }
  printf -v trap_handler_address '0x%08x' "$trap_handler_address"
  trap_handler_alignment=4
fi

{
  printf 'field\tvalue\n'
  printf 'status\tPASS\n'
  printf 'config\t%s\n' "$config"
  printf 'build_contract_sha256\t%s\n' "$(sha256sum "$contract" | awk '{print $1}')"
  printf 'generated_lock_sha256\t%s\n' "$(sha256sum "$generated_out/lock.yaml" | awk '{print $1}')"
  printf 'trap_handler_address\t%s\n' "$trap_handler_address"
  printf 'trap_handler_alignment\t%s\n' "$trap_handler_alignment"
  awk 'NR > 1 { print }' "$firmware_out/firmware_manifest.tsv"
} >"$firmware_out/project_firmware_manifest.tsv"

printf 'SOCGEN_PROJECT_FIRMWARE_BUILD_PASS config=%s elf=%s/firmware.elf\n' "$config" "$firmware_out"
