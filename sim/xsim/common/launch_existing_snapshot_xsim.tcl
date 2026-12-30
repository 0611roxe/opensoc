if {![info exists ::env(SOCGEN_XSIM_SNAPSHOT)] || $::env(SOCGEN_XSIM_SNAPSHOT) eq ""} {
  error "SOCGEN_XSIM_SNAPSHOT is required"
}
if {![info exists ::env(SOCGEN_XSIM_RUN_TCL)] || $::env(SOCGEN_XSIM_RUN_TCL) eq ""} {
  error "SOCGEN_XSIM_RUN_TCL is required"
}

set snapshot $::env(SOCGEN_XSIM_SNAPSHOT)
set run_tcl [file normalize $::env(SOCGEN_XSIM_RUN_TCL)]
if {![file exists $run_tcl]} {
  error "SOCGEN_XSIM_RUN_TCL does not exist: $run_tcl"
}

puts "SOCGEN_XSIM_EXISTING_SNAPSHOT_BEGIN snapshot=$snapshot run_tcl=$run_tcl"
xsim $snapshot -tclbatch $run_tcl
