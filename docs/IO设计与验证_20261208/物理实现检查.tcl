# Read-only design analysis apart from report files. Run with the project closed
# elsewhere, from a writable analysis directory. Does not reimplement or program.
# Usage: vivado -mode batch -source <this.tcl> -tclargs <routed.dcp> <report-dir>
if {$argc != 2} {error "Expected routed.dcp and report directory"}
set dcp [file normalize [lindex $argv 0]]
set out [file normalize [lindex $argv 1]]
if {![file exists $dcp]} {error "Checkpoint not found: $dcp"}
file mkdir $out
open_checkpoint $dcp
report_utilization -hierarchical -file [file join $out utilization_hierarchical.rpt]
report_timing_summary -report_unconstrained -file [file join $out timing_summary.rpt]
report_design_analysis -congestion -file [file join $out congestion.rpt]
report_high_fanout_nets -file [file join $out high_fanout.rpt]
report_clock_interaction -file [file join $out clock_interaction.rpt]
report_cdc -details -file [file join $out cdc.rpt]
report_methodology -file [file join $out methodology.rpt]
report_control_sets -verbose -file [file join $out control_sets.rpt]
report_drc -file [file join $out drc.rpt]
close_design
puts "REPORT_GENERATION_COMPLETE: inspect every report; this is not an automatic pass verdict"
