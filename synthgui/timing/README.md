# Timing calibration of nextpnr against Vivado

`xc7vx485t-2.slow.cal.json` is a `--timing-cal` file for nextpnr's chipdb generator
(`himbaechel/uarch/xilinx/gen/xilinx_gen.py`, branch `physopt`): the wire-class scale factors and
LUT-pin delays of the 2026-11-09 fit, with the maximum delays rescaled to Vivado's slow corner and
the minimum delays to its fast corner, and a `dsp48e1` table of arcs through the DSP block (the
chipdb had none: a path through a multiplier was invisible). Only A->P and B->P in that table are
read off Vivado; the other DSP figures are data-sheet estimates.

How it was fitted (2026-11-25, legend64 on the VC707, one netlist and seed):

1. route with nextpnr and `-o arc-delays=arcs.txt` (routed delay and setup slack of every sink);
2. take that route into Vivado with json2dcp (`json_drc-portable/tools/run_vivado_timing.sh`) and
   dump its endpoints (`../vivado_endpoints.tcl`, or `ep_loc.tcl` here, which also gives each
   endpoint's site and bel so the two can be matched by placement);
3. `epfit.py arcs.txt <endpoint dir>` fits nextpnr's delay against Vivado's, endpoint by endpoint.

With every endpoint matched by placement (`eploc_fit.py`, all 34,778 of them) the relation was
nextpnr = 0.49 ns + 0.91 x Vivado before the last correction: a fixed part slightly too large and a
proportional part 9% too small, so the longest paths, which set the headline frequency, were 8 to
10% optimistic. After a further 1/0.91 on the maximum delays (this file): 1.02 overall (10% to 90%:
0.95 to 1.12), and worst against worst 17.98 ns in nextpnr and 18.28 ns in Vivado, 55.6 and
54.7 MHz. By class: flip-flop data 1.05 to 1.09, enables and resets 1.01 to 1.02, block RAM read
address 0.95, write address 1.04, LUT-RAM write enable 1.09. The history of the ratio: 0.67 with
the old calibration, 0.88, 0.97 (by name, flip-flops only), then this.

On the board the same route passed up to 71.4 MHz where Vivado's slow corner gives 53 MHz and its
fast corner 85 MHz.
