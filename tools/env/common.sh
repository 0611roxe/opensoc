#!/usr/bin/env bash
# Shared project paths, firmware toolchain and resource defaults.
# Sourced by the tool-specific environment entry points in this directory.

SOCGEN_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd) || { return 1 2>/dev/null || exit 1; }
export SOCGEN_ROOT
export SOCGEN_BUILD_ROOT="$SOCGEN_ROOT/build"
export SOCGEN_RISCV_TOOLCHAIN_BIN="${SOCGEN_RISCV_TOOLCHAIN_BIN:-$HOME/riscv-toolchain/bin}"
if [[ -d "$SOCGEN_RISCV_TOOLCHAIN_BIN" ]]; then
  case ":$PATH:" in
    *":$SOCGEN_RISCV_TOOLCHAIN_BIN:"*) ;;
    *) export PATH="$SOCGEN_RISCV_TOOLCHAIN_BIN:$PATH" ;;
  esac
fi

export PROJECT_MEMORY_LIMIT_GIB="${PROJECT_MEMORY_LIMIT_GIB:-512}"
if [[ -z "${HOST_MEMORY_LIMIT_GIB:-}" && -r /proc/meminfo ]]; then
  SOCGEN_HOST_MEMORY_GIB=$(awk '/MemTotal:/ { print int($2 / 1024 / 1024) }' /proc/meminfo)
  export HOST_MEMORY_LIMIT_GIB=$((SOCGEN_HOST_MEMORY_GIB * 60 / 100))
  unset SOCGEN_HOST_MEMORY_GIB
fi
export MEMORY_POLL_SECONDS="${MEMORY_POLL_SECONDS:-1}"

socgen_env_info() {
  printf 'SOCGEN_ROOT=%s\n' "$SOCGEN_ROOT"
  printf 'SOCGEN_BUILD_ROOT=%s\n' "$SOCGEN_BUILD_ROOT"
  printf 'SOCGEN_RISCV_TOOLCHAIN_BIN=%s\n' "$SOCGEN_RISCV_TOOLCHAIN_BIN"
  printf 'PROJECT_MEMORY_LIMIT_GIB=%s\n' "$PROJECT_MEMORY_LIMIT_GIB"
  printf 'HOST_MEMORY_LIMIT_GIB=%s\n' "${HOST_MEMORY_LIMIT_GIB:-unset}"
}
