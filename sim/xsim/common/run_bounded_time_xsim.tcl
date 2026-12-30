if {![info exists ::env(SOCGEN_XSIM_STOP_TIME)] || $::env(SOCGEN_XSIM_STOP_TIME) eq ""} {
  error "SOCGEN_XSIM_STOP_TIME is required, for example 50us"
}

set stop_time $::env(SOCGEN_XSIM_STOP_TIME)
if {![regexp {^[1-9][0-9]*(fs|ps|ns|us|ms|s)$} $stop_time]} {
  error "SOCGEN_XSIM_STOP_TIME must be a positive integer followed by fs, ps, ns, us, ms, or s"
}

puts "SOCGEN_XSIM_BOUNDED_BEGIN stop_time=$stop_time"
run $stop_time
puts "SOCGEN_XSIM_BOUNDED_REACHED stop_time=$stop_time"
quit
