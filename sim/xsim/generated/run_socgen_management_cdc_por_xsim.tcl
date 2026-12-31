set repo_root [file normalize [file join [file dirname [info script]] ../../..]]
if {![info exists ::env(SOCGEN_MANAGEMENT_CDC_POR_GENERATED_OUT)]} {
  puts stderr "SOCGEN_MANAGEMENT_CDC_POR_GENERATED_OUT is required"
  exit 2
}
set generated_out [file normalize $::env(SOCGEN_MANAGEMENT_CDC_POR_GENERATED_OUT)]
set filelist [file join $generated_out verilator.f]
if {![file exists $filelist]} {
  puts stderr "generated simulation filelist is missing: $filelist"
  exit 2
}
if {[info exists ::env(SOCGEN_XELAB_THREADS)] && $::env(SOCGEN_XELAB_THREADS) ne "2"} {
  puts stderr "SOCGEN_XELAB_THREADS must be 2"
  exit 2
}

cd $generated_out
set fh [open $filelist r]
set filelist_text [read $fh]
close $fh
set compile_args [list]
foreach raw_line [split $filelist_text "\n"] {
  set line [string trim $raw_line]
  if {$line eq ""} { continue }
  if {[string match "+define+*" $line]} {
    lappend compile_args -d [string range $line 8 end]
  } elseif {[string match "+incdir+*" $line]} {
    lappend compile_args -i [string range $line 8 end]
  } else {
    lappend compile_args $line
  }
}
exec xvlog --sv --relax -d XSIM -d COMMON_CELLS_ASSERTS_OFF \
  -work xil_defaultlib {*}$compile_args
set python [expr {[info exists ::env(PYTHON)] ? $::env(PYTHON) : "python3"}]
set top [exec $python -c {import sys,yaml; print("socgen_" + yaml.safe_load(open(sys.argv[1]))["name"] + "_typed_chain_smoke")} [file join $generated_out normalized.yaml]]
exec xelab --mt 2 --standalone --timescale 1ns/1ps \
  -s socgen_management_cdc_por_sim \
  xil_defaultlib.$top

set snapshot [file join $generated_out xsim.dir socgen_management_cdc_por_sim axsim]
if {![file executable $snapshot]} {
  puts stderr "standalone management CDC/POR snapshot is missing"
  exit 1
}
puts "SOCGEN_MANAGEMENT_CDC_POR_XSIM_BUILD_PASS snapshot=$snapshot threads=2"
