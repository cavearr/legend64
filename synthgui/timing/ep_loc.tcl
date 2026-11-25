# ep_loc.tcl <dcp> <xdc> <clock net> <out.tsv>: every setup endpoint of one clock at the slow corner, with where its cell
# sits (site, bel) and the pin's name on the cell, so that it can be matched to nextpnr's endpoint by placement.
lassign $argv dcp xdc cn out
open_checkpoint $dcp
read_xdc -unmanaged $xdc
set clk [get_clocks -of [get_nets $cn]]
config_timing_corners -corner Slow -delay_type min_max
config_timing_corners -corner Fast -delay_type none
set f [open $out w]
puts $f "site\tbel\tpin\treftype\tslack\tdatapath\tlogic\tnet\tlevels\tskew\trequirement\tuncertainty\tendpoint"
foreach p [get_timing_paths -from $clk -to $clk -setup -max_paths 200000 -nworst 1 -unique_pins] {
    set ep [get_property ENDPOINT_PIN $p]; set c [get_cells -of_objects $ep]
    puts $f "[get_property LOC $c]\t[get_property BEL $c]\t[get_property REF_PIN_NAME $ep]\t[get_property REF_NAME $c]\t[get_property SLACK $p]\t[get_property DATAPATH_DELAY $p]\t[get_property DATAPATH_LOGIC_DELAY $p]\t[get_property DATAPATH_NET_DELAY $p]\t[get_property LOGIC_LEVELS $p]\t[get_property SKEW $p]\t[get_property REQUIREMENT $p]\t[get_property UNCERTAINTY $p]\t$ep"
}
close $f
exit
