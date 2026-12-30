if {![info exists ::env(SOCGEN_PERFORMANCE_BUILD_DIR)]} {
  error "SOCGEN_PERFORMANCE_BUILD_DIR is required"
}
if {![info exists ::env(SOCGEN_PERFORMANCE_TOP)]} {
  error "SOCGEN_PERFORMANCE_TOP is required"
}
if {[info exists ::env(SOCGEN_XELAB_THREADS)] && $::env(SOCGEN_XELAB_THREADS) ne "2"} {
  error "SOCGEN_XELAB_THREADS must be 2"
}

set build_dir [file normalize $::env(SOCGEN_PERFORMANCE_BUILD_DIR)]
set top $::env(SOCGEN_PERFORMANCE_TOP)
set performance_mode "read"
if {[info exists ::env(SOCGEN_PERFORMANCE_MODE)]} {
  set performance_mode $::env(SOCGEN_PERFORMANCE_MODE)
}
if {$performance_mode ni {read write protocol}} {
  error "SOCGEN_PERFORMANCE_MODE must be read, write, or protocol"
}
set snapshot "${top}_sim"
set filelist [file join $build_dir vivado.f]
if {![file exists $filelist]} {
  error "generated Vivado filelist is missing: $filelist"
}
file mkdir $build_dir
cd $build_dir

if {[catch {
  exec xvlog --sv -d XSIM -d COMMON_CELLS_ASSERTS_OFF -work xil_defaultlib \
    -f $filelist > xvlog.log 2>@1
} message]} {
  puts stderr "generated performance xvlog failed: $message"
  exit 1
}
if {[catch {
  exec xelab --mt 2 --standalone --timescale 1ns/1ps \
    -s $snapshot xil_defaultlib.$top > xelab.log 2>@1
} message]} {
  puts stderr "generated performance xelab failed: $message"
  exit 1
}

set lib_dir [file join $::env(XILINX_VIVADO) lib lnx64.o]
if {[info exists ::env(LD_LIBRARY_PATH)]} {
  set env(LD_LIBRARY_PATH) "$lib_dir:$::env(LD_LIBRARY_PATH)"
} else {
  set env(LD_LIBRARY_PATH) $lib_dir
}
set axsim [file join $build_dir xsim.dir $snapshot axsim]
if {![file executable $axsim]} {
  error "standalone generated performance snapshot is missing: $axsim"
}
if {[catch {exec $axsim --runall > xsim.log 2>@1} message]} {
  puts stderr "generated performance XSim runtime failed: $message"
  exit 1
}

set fh [open xsim.log r]
set result [read $fh]
close $fh
if {$performance_mode eq "protocol"} {
  set mode_markers {
    SOCGEN_AXI_WRITE_PROTOCOL_MASTER_PASS
    SOCGEN_TYPED_CHAIN_WRITE_PROTOCOL_PASS
  }
} elseif {$performance_mode eq "write"} {
  set mode_markers {
    SOCGEN_AXI_OUTSTANDING_WRITE_METRICS
    SOCGEN_TYPED_CHAIN_WRITE_PERFORMANCE_METRICS
  }
} else {
  set mode_markers {
    SOCGEN_AXI_OUTSTANDING_READ_METRICS
    SOCGEN_TYPED_CHAIN_PERFORMANCE_METRICS
  }
}
set required_markers [concat $mode_markers {
  SOCGEN_TYPED_CHAIN_RUNTIME_PASS
  SOCGEN_TYPED_CHAIN_SMOKE_PASS
}]
foreach marker $required_markers {
  if {![string match "*$marker*" $result]} {
    puts stderr "generated performance marker is missing: $marker"
    exit 1
  }
}
puts "SOCGEN_PERFORMANCE_GENERATED_XSIM_PASS top=$top build=$build_dir threads=2"
