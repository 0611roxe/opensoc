set out [file normalize $::env(SOCGEN_PROJECT_BOOT_XSIM_OUT)]
set threads $::env(SOCGEN_XELAB_THREADS)
if {$threads ne "2"} {
  error "SOCGEN_XELAB_THREADS must be exactly 2"
}
set filelist [file normalize $::env(SOCGEN_PROJECT_BOOT_XSIM_FILELIST)]
set firmware [file normalize $::env(SOCGEN_PROJECT_BOOT_XSIM_FIRMWARE)]
set top $::env(SOCGEN_PROJECT_BOOT_XSIM_TOP)
set snapshot $::env(SOCGEN_PROJECT_BOOT_XSIM_SNAPSHOT)
set pass_marker $::env(SOCGEN_PROJECT_BOOT_XSIM_PASS_MARKER)
set action $::env(SOCGEN_PROJECT_BOOT_XSIM_ACTION)
# The generated testbench opens this file at runtime.  Keeping the path
# relative to the snapshot directory makes a verified xelab cache entry
# relocatable between generated-project work directories.
set firmware_define "$::env(SOCGEN_PROJECT_BOOT_XSIM_MEMORY_DEFINE)=\"firmware/firmware.mem\""
if {$action ni {build run all}} {
  error "SOCGEN_PROJECT_BOOT_XSIM_ACTION must be build, run, or all"
}
if {![file exists $filelist] || ![file exists $firmware]} {
  error "generated project boot XSim input is missing"
}

cd $out
if {$action in {build all}} {
  exec xvlog --sv --relax -d XSIM -d $firmware_define -work xil_defaultlib \
    -f $filelist > [file join $out xvlog.log] 2>@1
  exec xelab --relax --standalone --debug off --timescale 1ns/1ps \
    --notimingchecks --nospecify -mt $threads xil_defaultlib.$top -s $snapshot \
    > [file join $out xelab.log] 2>@1
}
if {$action in {run all}} {
  set axsim [file join $out xsim.dir $snapshot axsim]
  if {![file executable $axsim]} {
    error "generated project boot XSim snapshot is missing"
  }
  # The shell runner owns argument validation and serializes one plusarg per line.
  set args_file [open $::env(SOCGEN_PROJECT_BOOT_XSIM_PLUSARGS) r]
  set runtime_args [list]
  while {[gets $args_file argument] >= 0} {
    if {![regexp {^\+SOCGEN_[A-Z0-9_]+=[0-9]+$} $argument]} {
      close $args_file
      error "invalid generated project runtime argument: $argument"
    }
    lappend runtime_args --testplusarg [string range $argument 1 end]
  }
  close $args_file
  # Preserve the current transcript even when the kernel exits with an error.
  exec $axsim {*}$runtime_args --runall > [file join $out run.log] 2>@1
  set log [open [file join $out run.log] r]
  set result [read $log]
  close $log
  if {[string first $pass_marker $result] < 0} {
    puts stderr $result
    error "generated project boot XSim PASS marker missing"
  }
}
puts "SOCGEN_PROJECT_BOOT_XSIM_TCL_PASS action=$action top=$top threads=$threads"
