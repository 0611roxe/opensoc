#!/usr/bin/env bash
set -euo pipefail
helper=$1
work=$2
source "$helper"
# Cache payload integrity is tested above; here model its readiness to
# exercise ownership, timeout, cache arrival and concurrent builders.
socgen_cache_restore() { [[ -f $1/ready ]]; }
entry="$work/entry"
socgen_cache_acquire "$entry" "$work/destination" 1
[[ $socgen_cache_status == MISS && $socgen_cache_lock == "$entry.lock" ]]
socgen_cache_release
[[ ! -d $entry.lock ]]

mkdir "$entry.lock"
if socgen_cache_acquire "$entry" "$work/destination" 1; then
  echo 'waiter acquired a foreign lock' >&2; exit 1
else
  [[ $? == 2 ]]
fi
[[ -z $socgen_cache_lock ]]
socgen_cache_release
[[ -d $entry.lock ]]
(
  # Another publisher produces a cache while still holding its lock.
  sleep() { mkdir -p "$entry"; touch "$entry/ready"; }
  socgen_cache_acquire "$entry" "$work/destination" 2
  [[ $socgen_cache_status == HIT && -z $socgen_cache_lock ]]
  socgen_cache_release
  [[ -d $entry.lock ]]
)
rmdir "$entry.lock"
rm "$entry/ready"

# Two real processes contend for one entry. An independent sentinel detects
# overlapping critical sections, and EXIT releases the owned lock on failure.
(
  trap socgen_cache_release EXIT
  socgen_cache_acquire "$entry" "$work/destination" 3
  mkdir "$work/critical"
  touch "$work/owner_ready"
  sleep 0.2
  rmdir "$work/critical"
) & owner=$!
for ((i=0; i<100; i++)); do
  [[ ! -f $work/owner_ready ]] || break
  sleep 0.01
done
[[ -f $work/owner_ready ]]
(
  trap socgen_cache_release EXIT
  socgen_cache_acquire "$entry" "$work/destination" 3
  mkdir "$work/critical"
  rmdir "$work/critical"
) & waiter=$!
wait "$owner"
wait "$waiter"
[[ ! -d $entry.lock ]]
set +e
(
  trap socgen_cache_release EXIT
  socgen_cache_acquire "$entry" "$work/destination" 1
  exit 7
)
status=$?
set -e
[[ $status == 7 && ! -d $entry.lock ]]
echo 'SOCGEN_CACHE_LOCK_PASS ownership=1 timeout=1 foreign_lock_preserved=1 cache_arrival=1 contention=1 failure_cleanup=1'
