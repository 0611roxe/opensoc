# Integration smoke for generated SoC configuration artifacts.
# Usage: vivado -mode batch -source vivado_smoke.tcl -tclargs <socgen-output> [all|build|run]
set out [file normalize [lindex $argv 0]]
set action [lindex $argv 1]
if {$action eq ""} { set action all }
if {$action ni {all build run}} { error "expected all, build or run" }
set xelab_threads 4
if {[info exists ::env(SOCGEN_XELAB_THREADS)] && $::env(SOCGEN_XELAB_THREADS) ne ""} {
  if {![regexp {^[1-4]$} $::env(SOCGEN_XELAB_THREADS)]} {
    puts stderr "SOCGEN_VIVADO_ERROR SOCGEN_XELAB_THREADS must be in 1..4"
    exit 2
  }
  set xelab_threads $::env(SOCGEN_XELAB_THREADS)
}
if {![file isdirectory $out]} {
  puts stderr "SOCGEN_VIVADO_ERROR output directory does not exist: $out"
  exit 2
}
set generated [file join $out generated]
set lock_path [file join $out lock.yaml]
if {![file exists $lock_path]} {
  puts stderr "SOCGEN_VIVADO_ERROR lock file missing"
  exit 2
}
set fd [open $lock_path r]
set lock_text [read $fd]
close $fd
if {![regexp {config: ([A-Za-z][A-Za-z0-9_]*)} $lock_text -> config_name]} {
  puts stderr "SOCGEN_VIVADO_ERROR config name missing from lock"
  exit 2
}
set package [file join $generated "${config_name}_pkg.sv"]
set wiring_contract [file join $generated "${config_name}_wiring_contract.sv"]
set instance_contract [file join $generated "${config_name}_target_instance_contract.sv"]
set control_contract [file join $generated "${config_name}_control_binding_contract.sv"]
set target_port_contract [file join $generated "${config_name}_target_port_contract.sv"]
set integration_shell [file join $generated "${config_name}_integration_shell.sv"]
set smoke [file join $generated "${config_name}_smoke.sv"]
if {![file exists $package] || ![file exists $wiring_contract] || ![file exists $instance_contract] || ![file exists $control_contract] || ![file exists $target_port_contract] || ![file exists $integration_shell] || ![file exists $smoke]} {
  puts stderr "SOCGEN_VIVADO_ERROR generated smoke source closure missing"
  exit 2
}
set sim_name "socgen_${config_name}_smoke_sim"
if {$action ne "run"} {
  exec xvlog -sv -work xil_defaultlib $package $wiring_contract $instance_contract $control_contract $target_port_contract $integration_shell $smoke
  exec xelab --mt $xelab_threads --timescale 1ns/1ps -s $sim_name "xil_defaultlib.socgen_${config_name}_smoke"
}
if {$action eq "build"} { exit 0 }
set result [exec xsim $sim_name -runall]
puts $result
foreach marker {SOCGEN_WIRING_CONTRACT_PASS SOCGEN_TARGET_INSTANCE_CONTRACT_PASS SOCGEN_CONTROL_BINDING_CONTRACT_PASS SOCGEN_SMOKE_PASS} {
  if {[string first $marker $result] < 0} {
    puts stderr "SOCGEN_VIVADO_ERROR missing $marker"
    exit 1
  }
}
puts "SOCGEN_VIVADO_PASS config=$config_name threads=$xelab_threads"
