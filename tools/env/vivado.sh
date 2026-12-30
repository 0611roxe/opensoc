#!/usr/bin/env bash
# Source from any directory to prepare Vivado/XSim and the firmware toolchain.

# shellcheck source=common.sh
source "$(dirname "${BASH_SOURCE[0]}")/common.sh" || { return 1 2>/dev/null || exit 1; }

if [[ -r "$SOCGEN_ROOT/.local/vivado.sh" ]]; then
  source "$SOCGEN_ROOT/.local/vivado.sh" || return 1
fi
export SOCGEN_VIVADO_SETTINGS="${SOCGEN_VIVADO_SETTINGS:-${XILINX_VIVADO:-}/settings64.sh}"
export SOCGEN_VIVADO_LICENSE="${SOCGEN_VIVADO_LICENSE:-}"
export XILINXD_LICENSE_FILE="${XILINXD_LICENSE_FILE:-$SOCGEN_VIVADO_LICENSE}"
export SOCGEN_XELAB_THREADS="${SOCGEN_XELAB_THREADS:-2}"
if [[ ! -r "$SOCGEN_VIVADO_SETTINGS" ]]; then
  printf 'missing Vivado settings: %s\n' "$SOCGEN_VIVADO_SETTINGS" >&2
  return 1 2>/dev/null || exit 1
fi
# shellcheck disable=SC1090
source "$SOCGEN_VIVADO_SETTINGS" || { return 1 2>/dev/null || exit 1; }

socgen_vivado_env_check() {
  local tool
  for tool in vivado xvlog xelab xsim; do
    if ! command -v "$tool" >/dev/null 2>&1; then
      printf 'missing Vivado tool: %s\n' "$tool" >&2
      return 1
    fi
  done
  printf 'SOCGEN_VIVADO_ENV_PASS version=%s root=%s license=%s\n' \
    "$(vivado -version | sed -n '1p')" "${XILINX_VIVADO:-unset}" "$XILINXD_LICENSE_FILE"
}

socgen_vivado_env_info() {
  socgen_env_info
  printf 'SOCGEN_VIVADO_SETTINGS=%s\n' "$SOCGEN_VIVADO_SETTINGS"
  printf 'XILINX_VIVADO=%s\n' "${XILINX_VIVADO:-unset}"
  printf 'XILINXD_LICENSE_FILE=%s\n' "$XILINXD_LICENSE_FILE"
  printf 'SOCGEN_XELAB_THREADS=%s\n' "$SOCGEN_XELAB_THREADS"
  vivado -version
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  socgen_vivado_env_check && socgen_vivado_env_info
fi
