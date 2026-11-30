# SPDX-License-Identifier: Apache-2.0
# The core alone, out of context: area and timing with and without the vector unit.
# usage (in an empty directory): vivado -mode batch -source core_ooc.tcl -tclargs <rvv 0|1> <clock period, ns>
set root [file normalize [file dirname [info script]]/../..]
set rvv [lindex $argv 0]
set period [lindex $argv 1]
create_project -in_memory -part xc7vx485tffg1761-2
read_verilog -sv [list $root/rtl/legend64.sv $root/rtl/legend64_rvc.sv $root/rtl/legend64_fpu.sv $root/rtl/legend64_vec.sv]
synth_design -top legend64 -part xc7vx485tffg1761-2 -verilog_define SYNTHESIS -mode out_of_context -generic RVV=$rvv
create_clock -name clk -period $period [get_ports clk]
opt_design
report_utilization -file util_rvv$rvv.rpt
report_utilization -hierarchical -file util_hier_rvv$rvv.rpt
report_timing_summary -file timing_synth_rvv$rvv.rpt
report_timing -max_paths 12 -nworst 1 -file paths_synth_rvv$rvv.rpt
place_design
phys_opt_design
route_design
report_timing_summary -file timing_route_rvv$rvv.rpt
report_timing -max_paths 20 -nworst 1 -file paths_route_rvv$rvv.rpt
