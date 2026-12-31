#!/usr/bin/env bash
# Source from any directory to prepare the Verilator project workflow.

# shellcheck source=common.sh
source "$(dirname "${BASH_SOURCE[0]}")/common.sh" || { return 1 2>/dev/null || exit 1; }

socgen_verilator_env_check() {
  local tool
  bash "$SOCGEN_ROOT/tools/env/python.sh" >/dev/null || return 1
  for tool in verilator make gcc g++; do
    if ! command -v "$tool" >/dev/null 2>&1; then
      printf 'missing tool: %s\n' "$tool" >&2
      return 1
    fi
  done
  [[ -d "$SOCGEN_ROOT" ]] || { printf 'missing project: %s\n' "$SOCGEN_ROOT" >&2; return 1; }
  printf 'SOCGEN_VERILATOR_ENV_PASS verilator=%s project=%s build=%s\n' \
    "$(verilator --version | head -n 1)" "$SOCGEN_ROOT" "$SOCGEN_BUILD_ROOT"
}

socgen_verilator_env_info() {
  socgen_env_info
  verilator --version
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  socgen_verilator_env_check && socgen_verilator_env_info
fi
