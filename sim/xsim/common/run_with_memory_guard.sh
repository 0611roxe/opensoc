#!/usr/bin/env bash
# Run one OpenSoC command and contain its process-tree memory use.
#
# Linux page cache is reclaimable; MemTotal-MemAvailable measures allocation
# pressure without treating buff/cache as a leaked process. PSS attributes
# shared mappings proportionally to the OpenSoC command tree. Every observed child
# is retained with its /proc start time, so a forked child can still be killed
# after reparenting without ever matching a recycled PID from another job.
set -euo pipefail

project_memory_limit_gib=${PROJECT_MEMORY_LIMIT_GIB:-${MEMORY_LIMIT_GIB:-512}}
host_memory_limit_gib=${HOST_MEMORY_LIMIT_GIB:-}
host_memory_hard_percent=${HOST_MEMORY_HARD_PERCENT:-65}
host_memory_soft_percent=${HOST_MEMORY_SOFT_PERCENT:-60}
host_memory_soft_limit_gib=${HOST_MEMORY_SOFT_LIMIT_GIB:-}
poll_seconds=${MEMORY_POLL_SECONDS:-1}
terminate_grace_seconds=${MEMORY_TERMINATE_GRACE_SECONDS:-3}
recovery_seconds=${MEMORY_RECOVERY_SECONDS:-30}
stale_cleanup_enabled=${SOCGEN_STALE_CLEANUP_ENABLED:-1}
stale_cleanup_dry_run=${SOCGEN_STALE_CLEANUP_DRY_RUN:-0}
stale_min_age_seconds=${SOCGEN_STALE_MIN_AGE_SECONDS:-3600}
stale_min_pss_gib=${SOCGEN_STALE_MIN_PSS_GIB:-4}
stale_terminate_grace_seconds=${SOCGEN_STALE_TERMINATE_GRACE_SECONDS:-3}
stale_rescan_seconds=${SOCGEN_STALE_RESCAN_SECONDS:-60}
stale_audit_log=${SOCGEN_STALE_CLEANUP_AUDIT_LOG:-}
proc_root=${SOCGEN_MEMORY_GUARD_PROC_ROOT:-/proc}
clock_ticks=${SOCGEN_MEMORY_GUARD_CLK_TCK:-$(getconf CLK_TCK 2>/dev/null || printf '100')}
repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd -P)
current_uid=$(id -u)
command_pid=
command_pgid=
max_host_used_gib=0
max_project_pss_gib=0
declare -A owned_start_time=()
declare -A stale_processed_start_time=()
last_stale_scan_seconds=-1

host_total_kib() {
  awk '/MemTotal:/ { print $2; found = 1; exit }
       END { if (!found) exit 1 }' "$proc_root/meminfo"
}

memory_used_kib() {
  awk '/MemTotal:/ { total = $2 } /MemAvailable:/ { available = $2 }
       END { if (total <= 0 || available < 0) exit 1; printf "%d", total - available }' \
    "$proc_root/meminfo"
}

memory_used_gib() {
  printf '%d' $(( $(memory_used_kib) / 1024 / 1024 ))
}

process_tree_pids() {
  local parent_pid=$1
  local child_pid children
  printf '%s\n' "$parent_pid"
  if [[ -r "$proc_root/$parent_pid/task/$parent_pid/children" ]]; then
    children=$(cat "$proc_root/$parent_pid/task/$parent_pid/children" 2>/dev/null || true)
    for child_pid in $children; do
      [[ $child_pid =~ ^[1-9][0-9]*$ ]] && process_tree_pids "$child_pid"
    done
  elif [[ $proc_root == /proc ]]; then
    while read -r child_pid; do
      process_tree_pids "$child_pid"
    done < <(pgrep -P "$parent_pid" 2>/dev/null || true)
  fi
}

pid_start_time() {
  local pid=$1
  local stat rest
  local -a fields
  [[ -r $proc_root/$pid/stat ]] || return 0
  stat=$(cat "$proc_root/$pid/stat" 2>/dev/null) || return 0
  rest=${stat##*) }
  read -r -a fields <<<"$rest"
  (( ${#fields[@]} > 19 )) && printf '%s' "${fields[19]}"
}

pid_parent() {
  local pid=$1
  local stat rest
  local -a fields
  [[ -r $proc_root/$pid/stat ]] || return 0
  stat=$(cat "$proc_root/$pid/stat" 2>/dev/null) || return 0
  rest=${stat##*) }
  read -r -a fields <<<"$rest"
  (( ${#fields[@]} > 1 )) && printf '%s' "${fields[1]}"
}

pid_pss_kib() {
  local pid=$1
  awk '/^Pss:/ { total += $2 } END { print total + 0 }' \
    "$proc_root/$pid/smaps_rollup" 2>/dev/null || true
}

remember_owned_tree() {
  local pid start_time
  [[ -n ${command_pid:-} ]] || return 0
  while read -r pid; do
    [[ $pid =~ ^[1-9][0-9]*$ ]] || continue
    start_time=$(pid_start_time "$pid")
    [[ -n $start_time ]] || continue
    owned_start_time["$pid"]=$start_time
  done < <(process_tree_pids "$command_pid")
}

owned_pid_is_live() {
  local pid=$1
  local start_time
  [[ -n ${owned_start_time[$pid]:-} ]] || return 1
  start_time=$(pid_start_time "$pid")
  [[ -n $start_time && $start_time == "${owned_start_time[$pid]}" ]]
}

owned_pss_gib() {
  local total_kib=0
  local pid pss
  remember_owned_tree
  for pid in "${!owned_start_time[@]}"; do
    owned_pid_is_live "$pid" || continue
    # Pss avoids charging shared XSim/Vivado mappings once per process.  A
    # short-lived child may disappear during sampling, which is harmless.
    pss=$(pid_pss_kib "$pid")
    total_kib=$((total_kib + ${pss:-0}))
  done
  printf '%d' $((total_kib / 1024 / 1024))
}

owned_pid_list() {
  local pid
  for pid in "${!owned_start_time[@]}"; do
    owned_pid_is_live "$pid" && printf '%s\n' "$pid"
  done
}

largest_owned_pid() {
  local pid pss_kib start_time
  local largest_pid=
  local largest_pss_kib=-1
  local largest_start_time=
  remember_owned_tree
  for pid in "${!owned_start_time[@]}"; do
    owned_pid_is_live "$pid" || continue
    pss_kib=$(pid_pss_kib "$pid")
    pss_kib=${pss_kib:-0}
    if (( pss_kib > largest_pss_kib )); then
      largest_pid=$pid
      largest_pss_kib=$pss_kib
      start_time=${owned_start_time[$pid]}
      largest_start_time=$start_time
    fi
  done
  [[ -n $largest_pid ]] || return 1
  printf '%s %s %s\n' "$largest_pid" "$largest_pss_kib" "$largest_start_time"
}

terminate_largest_owned() {
  local signal=$1
  local selected pid pss_kib start_time
  selected=$(largest_owned_pid) || return 1
  read -r pid pss_kib start_time <<<"$selected"
  echo "SOCGEN_MEMORY_GUARD_KILL_LARGEST signal=${signal} pid=${pid} start_time=${start_time} pss_kib=${pss_kib} root_pid=${command_pid}" >&2
  kill "-$signal" "$pid" 2>/dev/null || true
}

terminate_owned() {
  local signal=$1
  local -a pids
  remember_owned_tree
  # The guarded command starts in a private session.  Signal its process group
  # first so a Vivado/XSim child cannot escape merely by being reparented
  # between two /proc samples.  The retained PID/start-time list below remains
  # the fallback for children that deliberately create another process group.
  if [[ -n ${command_pgid:-} ]]; then
    kill "-$signal" -- "-$command_pgid" 2>/dev/null || true
  fi
  mapfile -t pids < <(owned_pid_list)
  (( ${#pids[@]} != 0 )) || return 0
  kill "-$signal" "${pids[@]}" 2>/dev/null || true
}

stale_audit() {
  local line=$*
  printf '%s\n' "$line" >&2
  if [[ -n $stale_audit_log ]]; then
    printf '%s\n' "$line" >>"$stale_audit_log"
  fi
}

audit_value() {
  local value=$1
  value=${value//$'\n'/_}
  value=${value//$'\r'/_}
  value=${value//$'\t'/_}
  value=${value// /_}
  printf '%s' "$value"
}

pid_owner_uid() {
  local pid=$1
  awk '/^Uid:/ { print $2; exit }' "$proc_root/$pid/status" 2>/dev/null || true
}

pid_comm() {
  local pid=$1
  head -n 1 "$proc_root/$pid/comm" 2>/dev/null || true
}

pid_cwd() {
  local pid=$1
  readlink -f "$proc_root/$pid/cwd" 2>/dev/null || true
}

pid_age_seconds() {
  local pid=$1
  local start_time uptime
  start_time=$(pid_start_time "$pid")
  uptime=$(awk '{ printf "%d", $1 }' "$proc_root/uptime" 2>/dev/null || true)
  [[ $start_time =~ ^[0-9]+$ && $uptime =~ ^[0-9]+$ ]] || return 1
  (( uptime >= start_time / clock_ticks )) || return 1
  printf '%d' $((uptime - start_time / clock_ticks))
}

stale_tool_is_allowed() {
  case $1 in
    vivado|vivado.bin|xsim|xsimk|xelab|xvlog|xvhdl|verilator|verilator_bin) return 0 ;;
    *) return 1 ;;
  esac
}

cwd_is_in_repo() {
  local cwd=$1
  [[ $cwd == "$repo_root" || $cwd == "$repo_root/"* ]]
}

stale_candidate_details() {
  local pid=$1
  local expected_start=${2:-}
  local start_time parent owner age pss_kib comm cwd
  [[ $pid =~ ^[1-9][0-9]*$ && -d "$proc_root/$pid" ]] || return 1
  start_time=$(pid_start_time "$pid")
  [[ $start_time =~ ^[0-9]+$ ]] || return 1
  [[ -z $expected_start || $start_time == "$expected_start" ]] || return 1
  [[ ${owned_start_time[$pid]:-} != "$start_time" ]] || return 1
  [[ ${stale_processed_start_time[$pid]:-} != "$start_time" ]] || return 1
  owner=$(pid_owner_uid "$pid")
  [[ $owner == "$current_uid" ]] || return 1
  parent=$(pid_parent "$pid")
  [[ $parent == 1 ]] || return 1
  comm=$(pid_comm "$pid")
  stale_tool_is_allowed "$comm" || return 1
  cwd=$(pid_cwd "$pid")
  [[ -n $cwd ]] && cwd_is_in_repo "$cwd" || return 1
  age=$(pid_age_seconds "$pid") || return 1
  (( age >= stale_min_age_seconds )) || return 1
  pss_kib=$(pid_pss_kib "$pid")
  [[ $pss_kib =~ ^[0-9]+$ ]] || return 1
  (( pss_kib >= stale_min_pss_gib * 1024 * 1024 )) || return 1
  printf '%s\t%s\t%s\t%s\t%s\n' "$pid" "$pss_kib" "$start_time" "$age" "$comm"
}

largest_stale_candidate() {
  local directory details pid pss start age comm
  local best_pid= best_pss=-1 best_start= best_age= best_comm=
  for directory in "$proc_root"/[1-9]*; do
    [[ -d $directory ]] || continue
    pid=${directory##*/}
    details=$(stale_candidate_details "$pid") || continue
    IFS=$'\t' read -r pid pss start age comm <<<"$details"
    if (( pss > best_pss || (pss == best_pss && pid < best_pid) )); then
      best_pid=$pid
      best_pss=$pss
      best_start=$start
      best_age=$age
      best_comm=$comm
    fi
  done
  [[ -n $best_pid ]] || return 1
  printf '%s\t%s\t%s\t%s\t%s\n' "$best_pid" "$best_pss" "$best_start" "$best_age" "$best_comm"
}

terminate_stale_candidate() {
  local pid=$1 expected_start=$2 pss_kib=$3 age=$4 comm=$5
  local cwd
  # Revalidate the complete predicate immediately before signalling. This also
  # closes PID-reuse and guarded-tree races between selection and action.
  stale_candidate_details "$pid" "$expected_start" >/dev/null || {
    stale_audit "SOCGEN_MEMORY_GUARD_STALE_REJECT pid=${pid} start_time=${expected_start} reason=revalidation"
    return 1
  }
  cwd=$(audit_value "$(pid_cwd "$pid")")
  stale_audit "SOCGEN_MEMORY_GUARD_STALE_SELECT pid=${pid} start_time=${expected_start} pss_kib=${pss_kib} age_seconds=${age} comm=${comm} cwd=${cwd} root_pid=${command_pid:-none}"
  if [[ $stale_cleanup_dry_run == 1 ]]; then
    stale_processed_start_time["$pid"]=$expected_start
    stale_audit "SOCGEN_MEMORY_GUARD_STALE_DRY_RUN signal=TERM pid=${pid} start_time=${expected_start}"
    return 0
  fi
  [[ $(pid_start_time "$pid") == "$expected_start" ]] || {
    stale_processed_start_time["$pid"]=$expected_start
    stale_audit "SOCGEN_MEMORY_GUARD_STALE_REJECT pid=${pid} start_time=${expected_start} reason=pre_signal_pid_reuse"
    return 1
  }
  kill -TERM "$pid" 2>/dev/null || {
    stale_processed_start_time["$pid"]=$expected_start
    stale_audit "SOCGEN_MEMORY_GUARD_STALE_SIGNAL_FAILED signal=TERM pid=${pid} start_time=${expected_start}"
    return 1
  }
  stale_audit "SOCGEN_MEMORY_GUARD_STALE_SIGNAL signal=TERM pid=${pid} start_time=${expected_start}"
  sleep "$stale_terminate_grace_seconds"
  if kill -0 "$pid" 2>/dev/null; then
    if stale_candidate_details "$pid" "$expected_start" >/dev/null; then
      kill -KILL "$pid" 2>/dev/null || true
      stale_audit "SOCGEN_MEMORY_GUARD_STALE_SIGNAL signal=KILL pid=${pid} start_time=${expected_start}"
    else
      stale_audit "SOCGEN_MEMORY_GUARD_STALE_KILL_SKIPPED pid=${pid} start_time=${expected_start} reason=revalidation"
    fi
  fi
  stale_processed_start_time["$pid"]=$expected_start
}

cleanup_stale_for_host_pressure() {
  local used_kib selected pid pss_kib start_time age comm
  (( stale_cleanup_enabled == 1 )) || return 0
  used_kib=$(memory_used_kib)
  if (( used_kib < host_memory_soft_limit_kib )); then
    last_stale_scan_seconds=-1
    return 0
  fi
  if (( last_stale_scan_seconds >= 0 && SECONDS - last_stale_scan_seconds < stale_rescan_seconds )); then
    return 0
  fi
  last_stale_scan_seconds=$SECONDS
  stale_audit "SOCGEN_MEMORY_GUARD_STALE_SCAN_START host_used_kib=${used_kib} host_soft_limit_kib=${host_memory_soft_limit_kib} min_age_seconds=${stale_min_age_seconds} min_pss_kib=$((stale_min_pss_gib * 1024 * 1024)) root_pid=${command_pid:-none}"
  for (( stale_attempt = 0; stale_attempt < 1024; stale_attempt++ )); do
    used_kib=$(memory_used_kib)
    if (( used_kib < host_memory_soft_limit_kib )); then
      last_stale_scan_seconds=-1
      stale_audit "SOCGEN_MEMORY_GUARD_STALE_RECOVERED host_used_kib=${used_kib} host_soft_limit_kib=${host_memory_soft_limit_kib} attempts=${stale_attempt}"
      return 0
    fi
    remember_owned_tree
    selected=$(largest_stale_candidate) || {
      stale_audit "SOCGEN_MEMORY_GUARD_STALE_NO_ELIGIBLE host_used_kib=${used_kib} host_soft_limit_kib=${host_memory_soft_limit_kib} attempts=${stale_attempt}"
      return 0
    }
    IFS=$'\t' read -r pid pss_kib start_time age comm <<<"$selected"
    terminate_stale_candidate "$pid" "$start_time" "$pss_kib" "$age" "$comm" || true
  done
  stale_audit "SOCGEN_MEMORY_GUARD_STALE_ATTEMPT_LIMIT host_used_kib=$(memory_used_kib) attempts=1024"
}

cleanup() {
  terminate_owned TERM
}

positive_integer() {
  [[ $1 =~ ^[1-9][0-9]*$ ]]
}

zero_or_one() {
  [[ $1 == 0 || $1 == 1 ]]
}

configure_and_validate() {
  local total_kib
  positive_integer "$project_memory_limit_gib" || { echo "PROJECT_MEMORY_LIMIT_GIB must be a positive integer" >&2; return 2; }
  positive_integer "$host_memory_hard_percent" && (( host_memory_hard_percent <= 100 )) || {
    echo "HOST_MEMORY_HARD_PERCENT must be in 1..100" >&2; return 2; }
  positive_integer "$host_memory_soft_percent" && (( host_memory_soft_percent < host_memory_hard_percent )) || {
    echo "HOST_MEMORY_SOFT_PERCENT must be positive and below HOST_MEMORY_HARD_PERCENT" >&2; return 2; }
  for value_name in poll_seconds terminate_grace_seconds recovery_seconds stale_min_age_seconds \
                    stale_min_pss_gib stale_terminate_grace_seconds stale_rescan_seconds clock_ticks; do
    positive_integer "${!value_name}" || { echo "${value_name} must be a positive integer" >&2; return 2; }
  done
  zero_or_one "$stale_cleanup_enabled" || { echo "SOCGEN_STALE_CLEANUP_ENABLED must be 0 or 1" >&2; return 2; }
  zero_or_one "$stale_cleanup_dry_run" || { echo "SOCGEN_STALE_CLEANUP_DRY_RUN must be 0 or 1" >&2; return 2; }
  [[ -d $proc_root && -r $proc_root/meminfo && -r $proc_root/uptime ]] || {
    echo "SOCGEN_MEMORY_GUARD_PROC_ROOT must provide meminfo and uptime" >&2; return 2; }
  if [[ $proc_root != /proc && $stale_cleanup_dry_run != 1 ]]; then
    echo "non-/proc SOCGEN_MEMORY_GUARD_PROC_ROOT requires SOCGEN_STALE_CLEANUP_DRY_RUN=1" >&2
    return 2
  fi
  total_kib=$(host_total_kib) || { echo "cannot read MemTotal from $proc_root/meminfo" >&2; return 2; }
  if [[ -z $host_memory_limit_gib ]]; then
    host_memory_hard_limit_kib=$((total_kib * host_memory_hard_percent / 100))
    host_memory_limit_gib=$((host_memory_hard_limit_kib / 1024 / 1024))
    (( host_memory_limit_gib > 0 )) || host_memory_limit_gib=1
  else
    positive_integer "$host_memory_limit_gib" || { echo "HOST_MEMORY_LIMIT_GIB must be a positive integer" >&2; return 2; }
    host_memory_hard_limit_kib=$((host_memory_limit_gib * 1024 * 1024))
  fi
  positive_integer "$host_memory_limit_gib" || { echo "HOST_MEMORY_LIMIT_GIB must be a positive integer" >&2; return 2; }
  if [[ -n $host_memory_soft_limit_gib ]]; then
    positive_integer "$host_memory_soft_limit_gib" || { echo "HOST_MEMORY_SOFT_LIMIT_GIB must be a positive integer" >&2; return 2; }
    host_memory_soft_limit_kib=$((host_memory_soft_limit_gib * 1024 * 1024))
  else
    host_memory_soft_limit_kib=$((total_kib * host_memory_soft_percent / 100))
  fi
  stale_audit "SOCGEN_MEMORY_GUARD_POLICY host_total_kib=${total_kib} host_soft_limit_kib=${host_memory_soft_limit_kib} host_soft_percent=${host_memory_soft_percent} host_hard_limit_gib=${host_memory_limit_gib} host_hard_percent=${host_memory_hard_percent} host_hard_limit_kib=${host_memory_hard_limit_kib} stale_cleanup=${stale_cleanup_enabled} stale_dry_run=${stale_cleanup_dry_run}"
}

run_guard() {
  local host_used_kib host_used_gib project_pss_gib completed_pid command_status=0 limit_hit=0 recovery_deadline
  configure_and_validate || return $?
  trap cleanup EXIT INT TERM

  # At 60% pressure, reclaim only rigorously identified stale repo-owned tool
  # processes. The independent 65% admission gate remains fail-closed.
  cleanup_stale_for_host_pressure
  host_used_kib=$(memory_used_kib)
  host_used_gib=$((host_used_kib / 1024 / 1024))
  if (( host_used_kib > host_memory_hard_limit_kib )); then
    echo "SOCGEN_MEMORY_GUARD_ADMISSION_DENIED host_used_gib=${host_used_gib} host_limit_gib=${host_memory_limit_gib} project_limit_gib=${project_memory_limit_gib}" >&2
    return 75
  fi
  max_host_used_gib=$host_used_gib

  setsid --wait env SOCGEN_MEMORY_GUARD_ACTIVE=1 "$@" &
  command_pid=$!
  command_pgid=$command_pid

  while kill -0 "$command_pid" 2>/dev/null; do
    cleanup_stale_for_host_pressure
    host_used_kib=$(memory_used_kib)
    host_used_gib=$((host_used_kib / 1024 / 1024))
    # Persist PID/start-time ownership in this shell; owned_pss_gib is sampled
    # through command substitution and therefore cannot retain new array keys.
    remember_owned_tree
    project_pss_gib=$(owned_pss_gib)
    if (( host_used_gib > max_host_used_gib )); then
      max_host_used_gib=$host_used_gib
    fi
    if (( project_pss_gib > max_project_pss_gib )); then
      max_project_pss_gib=$project_pss_gib
    fi
    if (( host_used_kib > host_memory_hard_limit_kib || project_pss_gib > project_memory_limit_gib )); then
      echo "SOCGEN_MEMORY_GUARD_LIMIT host_used_gib=${host_used_gib} host_limit_gib=${host_memory_limit_gib} project_pss_gib=${project_pss_gib} project_limit_gib=${project_memory_limit_gib} root_pid=${command_pid}" >&2
      # Stop the largest verified member first, then the rest of the owned tree.
      terminate_largest_owned TERM || true
      sleep "$terminate_grace_seconds"
      for (( cleanup_attempt = 0; cleanup_attempt < 1024; cleanup_attempt++ )); do
        project_pss_gib=$(owned_pss_gib)
        (( project_pss_gib > 0 )) || break
        terminate_largest_owned KILL || break
        sleep 1
      done
      terminate_owned KILL
      limit_hit=1
      break
    fi
    sleep "$poll_seconds"
  done

  completed_pid=$command_pid
  wait "$command_pid" || command_status=$?
  command_pid=
  if (( limit_hit )); then
    recovery_deadline=$((SECONDS + recovery_seconds))
    while :; do
      project_pss_gib=$(owned_pss_gib)
      host_used_gib=$(memory_used_gib)
      if (( project_pss_gib <= project_memory_limit_gib )); then
        echo "SOCGEN_MEMORY_GUARD_RECOVERED root_pid=${completed_pid} host_used_gib=${host_used_gib} project_pss_gib=${project_pss_gib}" >&2
        break
      fi
      if (( SECONDS >= recovery_deadline )); then
        echo "SOCGEN_MEMORY_GUARD_RECOVERY_TIMEOUT root_pid=${completed_pid} host_used_gib=${host_used_gib} project_pss_gib=${project_pss_gib}" >&2
        break
      fi
      terminate_owned KILL
      sleep 1
    done
    echo "SOCGEN_MEMORY_GUARD_TERMINATED root_pid=${completed_pid} host_limit_gib=${host_memory_limit_gib} project_limit_gib=${project_memory_limit_gib}" >&2
    return 75
  fi
  if (( command_status == 0 )); then
    echo "SOCGEN_MEMORY_GUARD_PASS root_pid=${completed_pid} host_peak_gib=${max_host_used_gib} host_limit_gib=${host_memory_limit_gib} project_pss_peak_gib=${max_project_pss_gib} project_limit_gib=${project_memory_limit_gib}" >&2
  else
    echo "SOCGEN_MEMORY_GUARD_COMMAND_EXIT root_pid=${completed_pid} status=${command_status} host_peak_gib=${max_host_used_gib} host_limit_gib=${host_memory_limit_gib} project_pss_peak_gib=${max_project_pss_gib} project_limit_gib=${project_memory_limit_gib}" >&2
  fi
  return "$command_status"
}

main() {
  if (( $# == 0 )); then
    echo "usage: PROJECT_MEMORY_LIMIT_GIB=512 HOST_MEMORY_SOFT_PERCENT=60 HOST_MEMORY_HARD_PERCENT=65 $0 <command> [args...]" >&2
    return 2
  fi
  # A top-level guard owns the full worker tree. Nested guards are transparent.
  if [[ ${SOCGEN_MEMORY_GUARD_ACTIVE:-0} == 1 ]]; then
    exec "$@"
  fi
  run_guard "$@"
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  main "$@"
fi
