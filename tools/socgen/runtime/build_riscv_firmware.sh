#!/usr/bin/env bash
# Shared RISC-V bare-metal firmware builder.
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)
PYTHON=$(bash "$repo_root/tools/env/python.sh")
export PYTHON
out=${SOCGEN_FW_OUT:?SOCGEN_FW_OUT is required}
startup=${SOCGEN_FW_STARTUP:?SOCGEN_FW_STARTUP is required}
linker=${SOCGEN_FW_LINKER:?SOCGEN_FW_LINKER is required}
source_list=${SOCGEN_FW_SOURCES:?SOCGEN_FW_SOURCES is required (colon-separated)}
dependency_list=${SOCGEN_FW_DEPENDENCIES:-}
source_name=${SOCGEN_FW_SOURCE_NAME:-riscv_firmware}
image_base=${SOCGEN_FW_IMAGE_BASE:-0x01000000}
init_format=${SOCGEN_FW_INIT_FORMAT:-hex32le}
xlen=${SOCGEN_FW_XLEN:-32}
case "$xlen" in
  32)
    default_march=rv32im_zicsr_zifencei
    default_mabi=ilp32
    ;;
  64)
    default_march=rv64im_zicsr_zifencei
    default_mabi=lp64
    ;;
  *)
    echo "SOCGEN_FW_XLEN must be 32 or 64" >&2
    exit 2
    ;;
esac
march=${SOCGEN_FW_MARCH:-$default_march}
mabi=${SOCGEN_FW_MABI:-$default_mabi}
code_model=${SOCGEN_FW_CODE_MODEL:-medany}
image_limit=${SOCGEN_FW_IMAGE_LIMIT:-}

[[ -f $startup ]] || { echo "RISC-V firmware startup not found: $startup" >&2; exit 2; }
[[ -f $linker ]] || { echo "RISC-V firmware linker not found: $linker" >&2; exit 2; }
[[ $image_base =~ ^0[xX][0-9a-fA-F]+$ ]] || { echo "SOCGEN_FW_IMAGE_BASE must be hexadecimal" >&2; exit 2; }
case "$init_format" in
  hex32le|hex64le) ;;
  *) echo "SOCGEN_FW_INIT_FORMAT must be hex32le or hex64le" >&2; exit 2 ;;
esac
[[ $march == "rv${xlen}"* ]] || {
  echo "SOCGEN_FW_MARCH $march does not match XLEN $xlen" >&2
  exit 2
}
case "$xlen:$mabi" in
  32:ilp32|32:ilp32f|32:ilp32d|64:lp64|64:lp64f|64:lp64d) ;;
  *) echo "SOCGEN_FW_MABI $mabi is invalid for XLEN $xlen" >&2; exit 2 ;;
esac
[[ $code_model == medlow || $code_model == medany ]] || {
  echo "SOCGEN_FW_CODE_MODEL must be medlow or medany" >&2
  exit 2
}
[[ -z $image_limit || $image_limit =~ ^0[xX][0-9a-fA-F]+$ ]] || {
  echo "SOCGEN_FW_IMAGE_LIMIT must be empty or hexadecimal" >&2
  exit 2
}

IFS=: read -r -a sources <<< "$source_list"
(( ${#sources[@]} > 0 )) || { echo "SOCGEN_FW_SOURCES is empty" >&2; exit 2; }
for source in "${sources[@]}"; do
  [[ -f $source ]] || { echo "RISC-V firmware source not found: $source" >&2; exit 2; }
done
dependencies=()
if [[ -n $dependency_list ]]; then
  IFS=: read -r -a dependencies <<< "$dependency_list"
  for dependency in "${dependencies[@]}"; do
    [[ -f $dependency ]] || { echo "RISC-V firmware dependency not found: $dependency" >&2; exit 2; }
  done
fi

if command -v riscv-none-elf-gcc >/dev/null 2>&1; then
  prefix=riscv-none-elf-
else
  prefix=riscv64-unknown-elf-
fi
cc=${CC:-${prefix}gcc}
objcopy=${OBJCOPY:-${prefix}objcopy}
objdump=${OBJDUMP:-${prefix}objdump}
readelf=${READELF:-${prefix}readelf}
for tool in "$cc" "$objcopy" "$objdump" "$readelf"; do
  command -v "$tool" >/dev/null 2>&1 || { echo "RISC-V firmware tool not found: $tool" >&2; exit 2; }
done

# GCC releases predating the 20191213 RISC-V ISA split treat Zicsr and
# Zifencei as part of the base I extension and reject their explicit suffixes.
# Keep the requested ISA in the build contract, but use the equivalent legacy
# spelling when that is the only form accepted by the selected compiler.
effective_march=$march
if ! "$cc" "-march=$effective_march" "-mabi=$mabi" -x c -c /dev/null -o /dev/null \
    >/dev/null 2>&1; then
  legacy_march=${march//_zicsr/}
  legacy_march=${legacy_march//_zifencei/}
  if [[ $legacy_march != "$march" ]] &&
     "$cc" "-march=$legacy_march" "-mabi=$mabi" -x c -c /dev/null -o /dev/null \
       >/dev/null 2>&1; then
    effective_march=$legacy_march
  else
    echo "RISC-V firmware compiler does not support ISA $march for ABI $mabi" >&2
    exit 2
  fi
fi

common=(
  "-march=$effective_march" "-mabi=$mabi" "-mcmodel=$code_model" -mstrict-align
  -ffreestanding -nostdlib -nostartfiles -fno-builtin -fno-stack-protector
  -fno-pic -fno-ident -Os
)

extra_cflags=()
if [[ -n ${SOCGEN_FW_CFLAGS:-} ]]; then
  read -r -a extra_cflags <<< "$SOCGEN_FW_CFLAGS"
fi

# Include paths are separate arguments; shell whitespace must not split them.
if [[ -n ${SOCGEN_FW_INCLUDE_DIRS:-} ]]; then
  IFS=: read -r -a include_directories <<< "$SOCGEN_FW_INCLUDE_DIRS"
  for directory in "${include_directories[@]}"; do
    [[ -d $directory ]] || { echo "RISC-V include directory not found: $directory" >&2; exit 2; }
    extra_cflags+=("-I$directory")
  done
fi

mkdir -p "$out/objects"
out=$(cd "$out" && pwd)
export LC_ALL=C SOURCE_DATE_EPOCH=${SOURCE_DATE_EPOCH:-0}

startup_object="$out/objects/startup.o"
"$cc" "${common[@]}" "${extra_cflags[@]}" -c "$startup" -o "$startup_object"
objects=("$startup_object")
for index in "${!sources[@]}"; do
  object="$out/objects/source_${index}.o"
  "$cc" "${common[@]}" "${extra_cflags[@]}" -c "${sources[index]}" -o "$object"
  objects+=("$object")
done

"$cc" "${common[@]}" -T "$linker" -Wl,--gc-sections -Wl,--build-id=none \
  -Wl,-Map,"$out/firmware.map" -nostdlib -nostartfiles -static \
  "${objects[@]}" -lgcc -o "$out/firmware.elf"
effective_image_limit=${image_limit:-0x100000000}
"$PYTHON" "$repo_root/tools/socgen/artifacts/verify_firmware_elf.py" \
  --readelf "$readelf" --elf "$out/firmware.elf" \
  --base "$image_base" --limit "$effective_image_limit" --xlen "$xlen" \
  > "$out/firmware_elf_contract.tsv"
contract_field() {
  awk -F '\t' -v field="$1" '$1 == field { print $2; found=1 } END { if (!found) exit 1 }' \
    "$out/firmware_elf_contract.tsv"
}
entry_point=$(contract_field elf_entry_point)
elf_class=$(contract_field elf_class)
elf_machine=$(contract_field elf_machine)
load_start=$(contract_field load_segment_start)
load_end=$(contract_field load_segment_end_exclusive)
load_segment_count=$(contract_field load_segment_count)
load_executable_segment_count=$(contract_field load_executable_segment_count)
entry_in_executable_segment=$(contract_field entry_in_executable_segment)

"$objcopy" -O binary "$out/firmware.elf" "$out/firmware.bin"
case "$init_format" in
  hex32le) hexdump -v -e '/4 "%08x\n"' "$out/firmware.bin" > "$out/firmware.mem" ;;
  hex64le) hexdump -v -e '/8 "%016x\n"' "$out/firmware.bin" > "$out/firmware.mem" ;;
esac
"$objdump" -d -S "$out/firmware.elf" > "$out/firmware.dump"
atomic_instruction_count=$(awk '
  /^[[:space:]]*[0-9a-f]+:/ && $3 ~ /^(amo[a-z0-9_.]*|lr\.[wd]|sc\.[wd])$/ { count++ }
  END { print count + 0 }
' "$out/firmware.dump")
compiler_version=$("$cc" --version | head -n 1)
{
  printf 'field\tvalue\n'
  printf 'source_name\t%s\n' "$source_name"
  printf 'compiler\t%s\n' "$cc"
  printf 'compiler_version\t%s\n' "$compiler_version"
  printf 'xlen\t%s\n' "$xlen"
  printf 'architecture\t%s\n' "$march"
  printf 'compiler_architecture\t%s\n' "$effective_march"
  printf 'abi\t%s\n' "$mabi"
  printf 'code_model\t%s\n' "$code_model"
  printf 'elf_class\t%s\n' "$elf_class"
  printf 'elf_machine\t%s\n' "$elf_machine"
  printf 'load_segment_start\t0x%x\n' "$load_start"
  printf 'load_segment_end_exclusive\t0x%x\n' "$load_end"
  printf 'load_segment_count\t%s\n' "$load_segment_count"
  printf 'load_executable_segment_count\t%s\n' "$load_executable_segment_count"
  printf 'entry_in_executable_segment\t%s\n' "$entry_in_executable_segment"
  printf 'implemented_image_limit\t%s\n' "${image_limit:-not_set}"
  printf 'atomic_instruction_count\t%s\n' "$atomic_instruction_count"
  printf 'common_flags\t%s\n' "${common[*]}"
  printf 'extra_cflags\t%s\n' "${extra_cflags[*]}"
  printf 'configured_load_address\t%s\n' "$image_base"
  printf 'elf_entry_point\t%s\n' "$entry_point"
  printf 'init_format\t%s\n' "$init_format"
  printf 'startup_source\t%s\n' "$startup"
  printf 'startup_sha256\t%s\n' "$(sha256sum "$startup" | awk '{print $1}')"
  printf 'program_source\t%s\n' "${sources[0]}"
  printf 'program_sha256\t%s\n' "$(sha256sum "${sources[0]}" | awk '{print $1}')"
  for index in "${!sources[@]}"; do
    printf 'source_%s_path\t%s\n' "$index" "${sources[index]}"
    printf 'source_%s_sha256\t%s\n' "$index" "$(sha256sum "${sources[index]}" | awk '{print $1}')"
  done
  for index in "${!dependencies[@]}"; do
    printf 'dependency_%s_path\t%s\n' "$index" "${dependencies[index]}"
    printf 'dependency_%s_sha256\t%s\n' "$index" "$(sha256sum "${dependencies[index]}" | awk '{print $1}')"
  done
  printf 'linker_script\t%s\n' "$linker"
  printf 'linker_sha256\t%s\n' "$(sha256sum "$linker" | awk '{print $1}')"
  printf 'elf_sha256\t%s\n' "$(sha256sum "$out/firmware.elf" | awk '{print $1}')"
  printf 'elf_contract_sha256\t%s\n' "$(sha256sum "$out/firmware_elf_contract.tsv" | awk '{print $1}')"
  printf 'bin_sha256\t%s\n' "$(sha256sum "$out/firmware.bin" | awk '{print $1}')"
  printf 'mem_sha256\t%s\n' "$(sha256sum "$out/firmware.mem" | awk '{print $1}')"
  printf 'dump_sha256\t%s\n' "$(sha256sum "$out/firmware.dump" | awk '{print $1}')"
  printf 'map_sha256\t%s\n' "$(sha256sum "$out/firmware.map" | awk '{print $1}')"
} > "$out/firmware_manifest.tsv"

echo "SOCGEN_RISCV_FIRMWARE_BUILD_PASS source=$source_name elf=$out/firmware.elf mem=$out/firmware.mem"
