if {$argc < 5} {
  error "usage: generated_project_cdc_vivado.tcl <filelist> <top> <part> <xdc> <out>"
}

set filelist [file normalize [lindex $argv 0]]
set top [lindex $argv 1]
set part [lindex $argv 2]
set clock_xdc [file normalize [lindex $argv 3]]
set out [file normalize [lindex $argv 4]]
set threads [expr {[info exists ::env(SOCGEN_XELAB_THREADS)] ? $::env(SOCGEN_XELAB_THREADS) : 2}]
set expected_reset_sync_min [expr {[info exists ::env(SOCGEN_EXPECTED_RESET_SYNC_MIN)] ?
                                   $::env(SOCGEN_EXPECTED_RESET_SYNC_MIN) : 1}]

if {$threads ne "2"} {
  error "SOCGEN_XELAB_THREADS must be exactly 2"
}
if {![file exists $filelist] || ![file exists $clock_xdc]} {
  error "generated CDC input is missing"
}
file mkdir $out

set fh [open $filelist r]
set lines [split [read $fh] "\n"]
close $fh
set include_dirs {}
set defines {}
set sources {}
foreach line $lines {
  set entry [string trim $line]
  if {$entry eq "" || [string match "#*" $entry]} {
    continue
  }
  if {[string match "+incdir+*" $entry]} {
    lappend include_dirs [string range $entry 8 end]
  } elseif {[string match "+define+*" $entry]} {
    lappend defines [string range $entry 8 end]
  } elseif {[string match "-i *" $entry]} {
    lappend include_dirs [string trim [string range $entry 3 end]]
  } elseif {[string match "-d *" $entry]} {
    lappend defines [string trim [string range $entry 3 end]]
  } else {
    lappend sources [file normalize $entry]
  }
}
foreach source $sources {
  if {![file exists $source]} { error "generated CDC source does not exist: $source" }
}
foreach directory $include_dirs {
  if {![file isdirectory $directory]} { error "generated CDC include directory does not exist: $directory" }
}

set_param general.maxThreads 2
create_project -in_memory -part $part
# The generated filelist scopes assertion macros with source-group boundaries.
# Automatic sorting can interleave the two incompatible assertion headers.
set_property source_mgmt_mode None [current_project]
set_property include_dirs $include_dirs [current_fileset]
set_property verilog_define $defines [current_fileset]
read_verilog -sv {*}$sources
read_xdc -verbose $clock_xdc
synth_design -top $top -part $part -mode out_of_context -flatten_hierarchy none

set blackbox_cells [get_cells -quiet -hierarchical -filter {IS_BLACKBOX == 1}]
set blackbox_report [file join $out blackboxes.rpt]
set blackbox_fh [open $blackbox_report w]
puts $blackbox_fh "cell\tref_name"
foreach cell $blackbox_cells {
  puts $blackbox_fh "$cell\t[get_property REF_NAME $cell]"
}
close $blackbox_fh
if {[llength $blackbox_cells] != 0} {
  error "generated project synthesis contains unresolved black boxes: [llength $blackbox_cells] (see $blackbox_report)"
}

set reset_sync_cells [get_cells -quiet -hierarchical -filter {
  REF_NAME == ocn_reset_sync || ORIG_REF_NAME == ocn_reset_sync
}]
set reset_async_regs [get_cells -quiet -hierarchical -filter {ASYNC_REG == TRUE}]
set expected_reset_async_regs [expr {$expected_reset_sync_min * 2}]
if {[llength $reset_async_regs] < $expected_reset_async_regs} {
  error "generated reset synchronizer ASYNC_REG population is too small: [llength $reset_async_regs] < $expected_reset_async_regs"
}

set cdc_report [file join $out cdc.rpt]
set timing_report [file join $out timing.rpt]
set drc_report [file join $out drc.rpt]
report_cdc -details -file $cdc_report
report_timing_summary -delay_type max -max_paths 20 -file $timing_report
report_drc -file $drc_report
write_checkpoint -force [file join $out generated_project_cdc.dcp]

set worst_paths [get_timing_paths -quiet -delay_type max -max_paths 1 -nworst 1]
set timing_wns [expr {[llength $worst_paths] == 0 ? "NA" : [get_property SLACK [lindex $worst_paths 0]]}]
set timing_status [expr {$timing_wns eq "NA" ? "NO_PATHS" : ($timing_wns < 0 ? "OBSERVED_VIOLATED" : "OBSERVED_MET")}]
set drc_error_count [llength [get_drc_violations -quiet -filter {SEVERITY == Error}]]
set drc_critical_count [llength [get_drc_violations -quiet -filter {SEVERITY == {Critical Warning}}]]

set report_fh [open $cdc_report r]
set report_text [read $report_fh]
close $report_fh
set critical_count [regexp -all -line {^\s*[0-9]+\s+CDC-[0-9]+\s+Critical} $report_text]
set warning_count [regexp -all -line {^\s*[0-9]+\s+CDC-[0-9]+\s+Warning} $report_text]
set summary_fh [open [file join $out result.tsv] w]
puts $summary_fh "field\tvalue"
puts $summary_fh "status\tCOLLECT_PASS"
puts $summary_fh "top\t$top"
puts $summary_fh "part\t$part"
puts $summary_fh "threads\t$threads"
puts $summary_fh "sources\t[llength $sources]"
puts $summary_fh "blackboxes\t[llength $blackbox_cells]"
puts $summary_fh "clocks\t[llength [get_clocks -quiet]]"
puts $summary_fh "reset_sync_cells\t[llength $reset_sync_cells]"
puts $summary_fh "reset_async_regs\t[llength $reset_async_regs]"
puts $summary_fh "expected_reset_domains\t$expected_reset_sync_min"
puts $summary_fh "cdc_critical\t$critical_count"
puts $summary_fh "cdc_warning\t$warning_count"
puts $summary_fh "timing_status\t$timing_status"
puts $summary_fh "timing_wns_ns\t$timing_wns"
puts $summary_fh "drc_error\t$drc_error_count"
puts $summary_fh "drc_critical\t$drc_critical_count"
close $summary_fh
if {$drc_error_count != 0 || $drc_critical_count != 0} {
  error "generated project DRC contains error/critical findings: error=$drc_error_count critical=$drc_critical_count"
}
puts "SOCGEN_GENERATED_PROJECT_CDC_COLLECT_PASS top=$top threads=2 reset_sync=[llength $reset_sync_cells] reset_async_regs=[llength $reset_async_regs] expected_domains=$expected_reset_sync_min critical=$critical_count warning=$warning_count timing=$timing_status wns_ns=$timing_wns drc_error=$drc_error_count drc_critical=$drc_critical_count"
