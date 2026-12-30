set segment_ns 100
set segment_count 1000
set warmup_ns 0
set checkpoint_fh ""
set signal_paths [list]

if {[info exists ::env(SOCGEN_XSIM_SEGMENT_NS)]} {
  set segment_ns $::env(SOCGEN_XSIM_SEGMENT_NS)
}
if {[info exists ::env(SOCGEN_XSIM_SEGMENT_COUNT)]} {
  set segment_count $::env(SOCGEN_XSIM_SEGMENT_COUNT)
}
if {[info exists ::env(SOCGEN_XSIM_WARMUP_NS)]} {
  set warmup_ns $::env(SOCGEN_XSIM_WARMUP_NS)
}
if {![string is integer -strict $segment_ns] || $segment_ns < 1} {
  error "SOCGEN_XSIM_SEGMENT_NS must be a positive integer"
}
if {![string is integer -strict $segment_count] || $segment_count < 1} {
  error "SOCGEN_XSIM_SEGMENT_COUNT must be a positive integer"
}
if {![string is integer -strict $warmup_ns] || $warmup_ns < 0} {
  error "SOCGEN_XSIM_WARMUP_NS must be a non-negative integer"
}
if {[info exists ::env(SOCGEN_XSIM_CHECKPOINT_LOG)]} {
  set checkpoint_fh [open $::env(SOCGEN_XSIM_CHECKPOINT_LOG) w]
}
if {[info exists ::env(SOCGEN_XSIM_SIGNAL_PATHS)] && $::env(SOCGEN_XSIM_SIGNAL_PATHS) ne ""} {
  foreach signal_path [split $::env(SOCGEN_XSIM_SIGNAL_PATHS) ";"] {
    set signal_path [string trim $signal_path]
    if {$signal_path ne ""} {
      lappend signal_paths $signal_path
    }
  }
}

proc emit_checkpoint {checkpoint_fh marker signal_paths} {
  set line "$marker sim_time=[current_time]"
  foreach signal_path $signal_paths {
    if {[catch {set value [get_value -radix hex $signal_path]} message]} {
      append line " signal_error={$signal_path:$message}"
    } else {
      append line " $signal_path=$value"
    }
  }
  puts $line
  flush stdout
  if {$checkpoint_fh ne ""} {
    puts $checkpoint_fh $line
    flush $checkpoint_fh
  }
}

puts "SOCGEN_XSIM_SEGMENTED_BEGIN warmup_ns=$warmup_ns segment_ns=$segment_ns segment_count=$segment_count signals=[llength $signal_paths]"
if {$warmup_ns > 0} {
  run ${warmup_ns}ns
  emit_checkpoint $checkpoint_fh "SOCGEN_XSIM_TIME_CHECKPOINT phase=warmup elapsed_ns=$warmup_ns" $signal_paths
}

for {set segment 1} {$segment <= $segment_count} {incr segment} {
  run ${segment_ns}ns
  set elapsed_ns [expr {$warmup_ns + $segment * $segment_ns}]
  set marker "SOCGEN_XSIM_TIME_CHECKPOINT phase=segment segment=$segment elapsed_ns=$elapsed_ns"
  emit_checkpoint $checkpoint_fh $marker $signal_paths
}
if {$checkpoint_fh ne ""} {
  close $checkpoint_fh
}
quit
