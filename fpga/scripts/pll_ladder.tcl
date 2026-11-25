# pll_ladder.tcl <route.dcp> <outdir>: the routed same-clock design with the memory controller's PLL
# set for other frequencies: 200 MHz in, VCO = 200 x M, the IDELAY reference kept at 200 MHz (VCO / M),
# the DDR3 clocks at VCO / d and the system clock at VCO / 4d. Placement and routing are not touched.
lassign $argv dcp out
open_checkpoint $dcp
file mkdir $out
set pll [get_cells -hier -filter {REF_NAME == PLLE2_ADV && NAME =~ *litedram*}]
puts "PLL $pll"
foreach {m d} {8 4  9 5  7 4  5 3  8 5  9 6  7 5  8 6  9 7  5 4  6 5  8 7  9 4} {
    set f [expr {50.0 * $m / $d}]
    set_property CLKFBOUT_MULT $m $pll
    set_property CLKOUT0_DIVIDE $m $pll
    set_property CLKOUT1_DIVIDE [expr {4 * $d}] $pll
    set_property CLKOUT2_DIVIDE $d $pll
    set_property CLKOUT3_DIVIDE $d $pll
    set tag [format "%05.1f" $f]
    set ws [get_property SLACK [get_timing_paths -max_paths 1 -setup]]
    set wh [get_property SLACK [get_timing_paths -max_paths 1 -hold]]
    puts "LADDER sys $tag MHz, DDR3 clock [format %.0f [expr {4 * $f}]] MHz (M $m, d $d): setup slack $ws, hold slack $wh"
    write_bitstream -force $out/sync_$tag.bit
}
