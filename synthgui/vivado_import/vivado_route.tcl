# Vivado routes its own placement of the mapper's netlist (place.dcp), nothing else changed
open_checkpoint place.dcp
set t0 [clock seconds]
route_design
puts "RESULT route_design [expr {[clock seconds] - $t0}] s"
write_checkpoint -force route.dcp
report_timing_summary -file timing_route.rpt -max_paths 10
report_route_status -file route_status.rpt
foreach c [get_clocks] {
    set p [get_timing_paths -quiet -setup -group $c -max_paths 1]
    if {$p ne {}} { puts "RESULT clock $c period [get_property PERIOD $c] slack [get_property SLACK $p] levels [get_property LOGIC_LEVELS $p] from [get_property STARTPOINT_PIN $p] to [get_property ENDPOINT_PIN $p]" }
}
