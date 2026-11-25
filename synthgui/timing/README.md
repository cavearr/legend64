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

nextpnr / Vivado slow corner over about 20,000 flip-flop endpoints: 0.67 with the old calibration,
0.88 after one rescaling, 0.97 (median 0.99, 10% to 90%: 0.91 to 1.07) with this file. The worst
endpoint still differs by about 10% between the tools (LUT-RAM write enables were not in the fit;
Vivado adds clock uncertainty); a fit by endpoint class is the next step.

On the board the same route passed up to 71.4 MHz where Vivado's slow corner gives 53 MHz and its
fast corner 85 MHz.
