#!/usr/bin/env bash
# Shared firmware/simulator cache ownership. Source from the project runner.
socgen_cache_lock=''
socgen_cache_status=DISABLED

socgen_cache_restore() {
  "${PYTHON:-python3}" "$repo_root/tools/socgen/lib/artifacts/compile_cache.py" restore "$1" "$2"
}

socgen_cache_release() {
  if [[ -n $socgen_cache_lock ]]; then
    rmdir "$socgen_cache_lock" || return
    socgen_cache_lock=''
  fi
}

# A successful return means either a verified cache HIT or a lock owned by this
# process (MISS). The caller must release that lock on both success and failure.
socgen_cache_acquire() {
  local entry=$1 destination=$2 attempts=${3:-600} attempt
  [[ -z $socgen_cache_lock ]] || { echo 'cache lock already owned' >&2; return 2; }
  [[ $attempts =~ ^[1-9][0-9]*$ ]] || { echo 'cache attempts must be positive' >&2; return 2; }
  socgen_cache_status=MISS
  mkdir -p "$(dirname "$entry")" || return
  for ((attempt=0; attempt<attempts; attempt++)); do
    if socgen_cache_restore "$entry" "$destination"; then
      socgen_cache_status=HIT
      return 0
    fi
    if mkdir "${entry}.lock" 2>/dev/null; then
      socgen_cache_lock="${entry}.lock"
      # A publisher may have finished between our restore attempt and mkdir.
      if socgen_cache_restore "$entry" "$destination"; then
        socgen_cache_release || return
        socgen_cache_status=HIT
      fi
      return 0
    fi
    if (( attempt + 1 < attempts )); then sleep 1; fi
  done
  echo "timed out waiting for cache lock: ${entry}.lock" >&2
  return 2
}
