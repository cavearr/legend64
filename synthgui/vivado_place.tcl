# SPDX-License-Identifier: Apache-2.0
# Place (only) a netlist from synthgui's mapper with Vivado, as a baseline for the open placers:
#   vivado -mode batch -source vivado_place.tcl -tclargs <netlist.edf> <open-flow xdc> <out dir>
# Nothing changes the netlist: no opt_design, and place_design without its physical synthesis
# (-no_psip), so every cell Vivado places is one the open flow has, under the same name.
# Writes the post-placement (estimated) timing, place.dcp, and placement.txt: one line per leaf
# cell, "<name> <ref> <site> <bel>", for importing the placement into nextpnr.
lassign $argv edf xdc out
file mkdir $out
set_part xc7vx485tffg1761-2
read_edif $edf
link_design -top legend64_vc707 -part xc7vx485tffg1761-2

set fi [open $xdc r]; set fo [open $out/pins.xdc w]
while {[gets $fi line] >= 0} {
    if {[string match "set_property *get_ports*" $line] || [string match "set_property *current_design*" $line]} {
        puts $fo $line
    }
}
close $fi; close $fo
read_xdc $out/pins.xdc
set_property INTERNAL_VREF 0.75 [get_iobanks 37]
set_property INTERNAL_VREF 0.75 [get_iobanks 38]
set_property INTERNAL_VREF 0.75 [get_iobanks 39]
set_property DCI_CASCADE {37 38} [get_iobanks 39]

create_clock -name sys_clk_p -period 5.0 [get_ports sys_clk_p]
create_clock -name sgmii_refclk_p -period 8.0 [get_ports sgmii_refclk_p]
set gtx [get_cells -hierarchical -filter {REF_NAME == GTXE2_CHANNEL}]
create_clock -name eth_txout -period 16.0 [get_pins -of_objects $gtx -filter {REF_PIN_NAME == TXOUTCLK}]
create_clock -name eth_rxout -period 16.0 [get_pins -of_objects $gtx -filter {REF_PIN_NAME == RXOUTCLK}]
set mmcm [get_cells -hierarchical -filter {NAME =~ *u_mmcm && REF_NAME =~ MMCME2*}]
set core_clks [get_clocks -of_objects [get_pins -of_objects $mmcm -filter {REF_PIN_NAME =~ CLKOUT* || REF_PIN_NAME == CLKFBOUT}]]
set mem_clks {}
foreach c [get_clocks -include_generated_clocks sys_clk_p] {
    if {[lsearch -exact $core_clks $c] < 0} {lappend mem_clks $c}
}
set_clock_groups -asynchronous -group $mem_clks -group $core_clks \
    -group [get_clocks -include_generated_clocks eth_txout] \
    -group [get_clocks -include_generated_clocks eth_rxout] -group [get_clocks sgmii_refclk_p]
set_false_path -to [get_ports {LED[*] UART_TX eth_rst_n}]
set_false_path -from [get_ports {GPIO_DIP_SW[*] GPIO_SW[*] UART_RX sys_rst}]
puts "core clocks: $core_clks"
report_clocks -file $out/clocks.rpt

set t0 [clock seconds]
place_design -no_psip
puts "RESULT place_design [expr {[clock seconds] - $t0}] s"
write_checkpoint -force $out/place.dcp
report_timing_summary -file $out/timing_place.rpt -max_paths 10
report_timing -setup -max_paths 50 -nworst 1 -file $out/paths_place.rpt
foreach c [get_clocks] {
    set p [get_timing_paths -quiet -setup -group $c -max_paths 1]
    if {$p ne {}} { puts "RESULT clock $c period [get_property PERIOD $c] slack [get_property SLACK $p] levels [get_property LOGIC_LEVELS $p] from [get_property STARTPOINT_PIN $p] to [get_property ENDPOINT_PIN $p]" }
}
report_utilization -file $out/util.rpt
set fo [open $out/placement.txt w]
foreach c [get_cells -hierarchical -filter {IS_PRIMITIVE}] {
    set bel [get_property BEL $c]
    set site [get_property LOC $c]
    puts $fo "$c [get_property REF_NAME $c] $site $bel"
}
close $fo
puts "RESULT placement written"
