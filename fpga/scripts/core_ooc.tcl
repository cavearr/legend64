# SPDX-License-Identifier: Apache-2.0
# The core alone, out of context: area and timing with and without the vector unit, dual issue and the
# bit-manipulation unit.
# usage (in an empty directory): vivado -mode batch -source core_ooc.tcl -tclargs <rvv 0|1> <clock period, ns> [dual 0|1] [bitmanip 0|1] [bm_fast 0|1]
set root [file normalize [file dirname [info script]]/../..]
lassign $argv rvv period dual bm bmf
if {$bmf eq ""} {set bmf 0}
if {$dual eq ""} {set dual 0}
if {$bm eq ""} {set bm 0}
set tag rvv${rvv}_d${dual}_bm${bm}${bmf}
create_project -in_memory -part xc7vx485tffg1761-2
read_verilog -sv [list $root/rtl/legend64.sv $root/rtl/legend64_bm.sv $root/rtl/legend64_rvc.sv $root/rtl/legend64_fpu.sv $root/rtl/legend64_vec.sv]
synth_design -top legend64 -part xc7vx485tffg1761-2 -verilog_define SYNTHESIS -mode out_of_context -generic RVV=$rvv \
    -generic DUAL_ISSUE=1'b$dual -generic BITMANIP=1'b$bm -generic BM_FAST=1'b$bmf
create_clock -name clk -period $period [get_ports clk]
opt_design
report_utilization -file util_$tag.rpt
report_utilization -hierarchical -file util_hier_$tag.rpt
report_timing_summary -file timing_synth_$tag.rpt
report_timing -max_paths 12 -nworst 1 -file paths_synth_$tag.rpt
puts "STAGE $tag synth WNS=[get_property SLACK [get_timing_paths -max_paths 1 -setup]]"
place_design
phys_opt_design
route_design
report_timing_summary -file timing_route_$tag.rpt
report_timing -max_paths 20 -nworst 1 -file paths_route_$tag.rpt
puts "STAGE $tag route WNS=[get_property SLACK [get_timing_paths -max_paths 1 -setup]]"
