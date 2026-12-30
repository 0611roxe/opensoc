#!/usr/bin/env bash
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd -P)
guard="$repo_root/sim/xsim/common/run_with_memory_guard.sh"
mkdir -p "$repo_root/build"
tmp=$(mktemp -d "$repo_root/build/ocn_memory_guard_test.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
mock_proc="$tmp/proc"
mkdir -p "$mock_proc"
printf 'MemTotal:       10485760 kB\nMemAvailable:    9437184 kB\n' >"$mock_proc/meminfo"
printf '10000.00 0.00\n' >"$mock_proc/uptime"

# The fixture represents a 10 GiB host. Use the guard's default percentages
# even when the parent shell has sourced the simulator environment.
unset HOST_MEMORY_LIMIT_GIB HOST_MEMORY_SOFT_LIMIT_GIB HOST_MEMORY_HARD_PERCENT HOST_MEMORY_SOFT_PERCENT
export SOCGEN_MEMORY_GUARD_PROC_ROOT="$mock_proc"
export SOCGEN_MEMORY_GUARD_CLK_TCK=100
export SOCGEN_STALE_CLEANUP_DRY_RUN=1
export SOCGEN_STALE_CLEANUP_AUDIT_LOG="$tmp/audit.log"
# shellcheck source=run_with_memory_guard.sh
source "$guard"

write_stat() {
  local pid=$1 comm=$2 ppid=$3 start=$4 field line
  line="$pid ($comm) S $ppid"
  for (( field = 5; field <= 21; field++ )); do
    line+=" 0"
  done
  printf '%s %s 0 0 0\n' "$line" "$start" >"$mock_proc/$pid/stat"
}

make_process() {
  local pid=$1 comm=$2 ppid=$3 start=$4 uid=$5 pss_kib=$6 cwd=$7
  mkdir -p "$mock_proc/$pid/task/$pid"
  write_stat "$pid" "$comm" "$ppid" "$start"
  printf 'Name:\t%s\nUid:\t%s\t%s\t%s\t%s\n' "$comm" "$uid" "$uid" "$uid" "$uid" >"$mock_proc/$pid/status"
  printf '%s\n' "$comm" >"$mock_proc/$pid/comm"
  printf 'Pss:            %s kB\n' "$pss_kib" >"$mock_proc/$pid/smaps_rollup"
  : >"$mock_proc/$pid/task/$pid/children"
  ln -s "$cwd" "$mock_proc/$pid/cwd"
}

gib_kib=$((1024 * 1024))
other_uid=$((current_uid + 1))
make_process 100 vivado       1 500000 "$current_uid" $((6 * gib_kib)) "$repo_root/build/stale100"
make_process 101 xsim         1 500000 "$current_uid" $((8 * gib_kib)) "$repo_root/build/stale101"
make_process 110 vivado       1 500000 "$current_uid" $((8 * gib_kib)) "$repo_root/build/stale110"
make_process 102 vivado       1 500000 "$other_uid"   $((9 * gib_kib)) "$repo_root/build/wrong_user"
make_process 103 vivado       1 500000 "$current_uid" $((9 * gib_kib)) /tmp
make_process 104 bash         1 500000 "$current_uid" $((9 * gib_kib)) "$repo_root/build/not_tool"
make_process 105 vivado       2 500000 "$current_uid" $((9 * gib_kib)) "$repo_root/build/not_orphan"
make_process 106 vivado       1 650000 "$current_uid" $((9 * gib_kib)) "$repo_root/build/young"
make_process 107 vivado       1 500000 "$current_uid" $((3 * gib_kib)) "$repo_root/build/small"
make_process 108 verilator_bin 1 500000 "$current_uid" $((10 * gib_kib)) "$repo_root/build/owned"
make_process 109 verilator_bin 1 500000 "$current_uid" $((5 * gib_kib)) "$repo_root/build/stale109"
owned_start_time[108]=500000

selected=$(largest_stale_candidate)
IFS=$'\t' read -r selected_pid selected_pss selected_start selected_age selected_comm <<<"$selected"
[[ $selected_pid == 101 && $selected_pss == $((8 * gib_kib)) ]] || {
  echo "largest eligible selection mismatch: $selected" >&2; exit 1; }

for rejected_pid in 102 103 104 105 106 107 108; do
  if stale_candidate_details "$rejected_pid" >/dev/null; then
    echo "ineligible mock PID $rejected_pid was accepted" >&2
    exit 1
  fi
done

# Any real signal in this test is a hard failure. Dry-run cleanup must bypass it.
kill() {
  echo "test attempted a real kill: $*" >&2
  return 99
}

sequence_file="$tmp/memory_sequence"
memory_used_kib() {
  local value
  value=$(head -n 1 "$sequence_file")
  sed -i '1d' "$sequence_file"
  printf '%s' "$value"
}

host_memory_soft_limit_kib=500
printf '500\n500\n499\n' >"$sequence_file"
: >"$tmp/audit.log"
cleanup_stale_for_host_pressure 2>"$tmp/cleanup_one.log"
grep -Fq 'SOCGEN_MEMORY_GUARD_STALE_SELECT pid=101 ' "$tmp/cleanup_one.log"
grep -Fq 'SOCGEN_MEMORY_GUARD_STALE_DRY_RUN signal=TERM pid=101 ' "$tmp/cleanup_one.log"
grep -Fq 'SOCGEN_MEMORY_GUARD_STALE_RECOVERED host_used_kib=499 ' "$tmp/cleanup_one.log"
! grep -Fq 'SOCGEN_MEMORY_GUARD_STALE_SELECT pid=100 ' "$tmp/cleanup_one.log"
cmp -s "$tmp/cleanup_one.log" "$tmp/audit.log" || {
  echo 'stale cleanup audit file differs from stderr audit' >&2; exit 1; }

# Re-run from a clean dry-run state. Equal-PSS candidates use the lower PID,
# then the next largest candidate is selected after a fresh scan.
stale_processed_start_time=()
last_stale_scan_seconds=-1
printf '600\n600\n590\n499\n' >"$sequence_file"
: >"$tmp/audit.log"
cleanup_stale_for_host_pressure 2>"$tmp/cleanup_two.log"
mapfile -t selected_order < <(sed -n 's/.*STALE_SELECT pid=\([0-9]*\).*/\1/p' "$tmp/cleanup_two.log")
[[ ${selected_order[*]} == '101 110' ]] || {
  echo "largest-PSS iteration order mismatch: ${selected_order[*]}" >&2; exit 1; }

# Selection is tied to /proc start time, so a recycled PID fails revalidation.
old_start=$(pid_start_time 109)
write_stat 109 verilator_bin 1 400000
if stale_candidate_details 109 "$old_start" >/dev/null; then
  echo 'PID start-time reuse was not rejected' >&2
  exit 1
fi

# Exercise TERM/KILL escalation against the mock PID namespace. The test kill
# function records arguments and never reaches the kernel.
write_stat 109 verilator_bin 1 500000
stale_processed_start_time=()
stale_cleanup_dry_run=0
signal_log="$tmp/mock_signals.log"
kill() {
  printf '%s\n' "$*" >>"$signal_log"
  return 0
}
sleep() { :; }
: >"$signal_log"
terminate_stale_candidate 109 500000 $((5 * gib_kib)) 5000 verilator_bin 2>"$tmp/mock_signal_audit.log"
mapfile -t mock_signals <"$signal_log"
[[ ${mock_signals[*]} == '-TERM 109 -0 109 -KILL 109' ]] || {
  echo "mock TERM/KILL escalation mismatch: ${mock_signals[*]}" >&2; exit 1; }
grep -Fq 'SOCGEN_MEMORY_GUARD_STALE_SIGNAL signal=TERM pid=109 ' "$tmp/mock_signal_audit.log"
grep -Fq 'SOCGEN_MEMORY_GUARD_STALE_SIGNAL signal=KILL pid=109 ' "$tmp/mock_signal_audit.log"
stale_cleanup_dry_run=1

# A fake proc namespace is test-only and cannot be combined with real signals.
set +e
env SOCGEN_MEMORY_GUARD_PROC_ROOT="$mock_proc" SOCGEN_MEMORY_GUARD_CLK_TCK=100 \
  SOCGEN_STALE_CLEANUP_DRY_RUN=0 PROJECT_MEMORY_LIMIT_GIB=1 \
  bash "$guard" /bin/true >"$tmp/fake_proc_reject.log" 2>&1
fake_proc_status=$?
set -e
[[ $fake_proc_status == 2 ]] || { echo "fake /proc real-signal mode returned $fake_proc_status" >&2; exit 1; }
grep -Fq 'non-/proc SOCGEN_MEMORY_GUARD_PROC_ROOT requires SOCGEN_STALE_CLEANUP_DRY_RUN=1' "$tmp/fake_proc_reject.log"

# Exercise the executable entry with the same fake /proc. Low host use means no
# candidate action, and non-/proc operation remains forcibly dry-run.
unset -f memory_used_kib kill sleep
integration_log="$tmp/integration.log"
env SOCGEN_MEMORY_GUARD_PROC_ROOT="$mock_proc" SOCGEN_MEMORY_GUARD_CLK_TCK=100 \
  SOCGEN_STALE_CLEANUP_DRY_RUN=1 SOCGEN_STALE_CLEANUP_ENABLED=1 \
  PROJECT_MEMORY_LIMIT_GIB=1 MEMORY_POLL_SECONDS=1 \
  bash "$guard" /bin/true >"$integration_log" 2>&1
grep -Fq 'host_soft_percent=60 host_hard_limit_gib=6 host_hard_percent=65' "$integration_log"
grep -Fq 'SOCGEN_MEMORY_GUARD_PASS ' "$integration_log"
! grep -Fq 'SOCGEN_MEMORY_GUARD_STALE_SELECT' "$integration_log"

echo 'SOCGEN_MEMORY_GUARD_STALE_CLEANUP_TEST_PASS eligible=4 rejected=7 largest=1 iterative=2 pid_reuse=1 dry_run=1 fake_proc_safe=1 mock_term_kill=1 policy=60/65'
