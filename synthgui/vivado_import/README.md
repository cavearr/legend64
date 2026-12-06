# Importing Vivado's placement and routing into nextpnr-himbaechel

These tools take Vivado's placement and routing of a netlist from synthgui's mapper and load them into
nextpnr-himbaechel (xilinx uarch). The result is a baseline that the open placer and router can be measured
against, and a way to find the cases where nextpnr refuses a placement or route that Vivado finds legal.

You need:
- nextpnr branch `import-on-tip` (openXC7/nextpnr). It provides `-o preplaced`, `-o vivado-routes` and `-o lut-pins`.
- json_drc-portable (jrrk2/json_drc-portable), for the RapidWright jars `rapidwright_dcp2xml.jar` and
  `rapidwright_dcp2routes.jar` and for `tools/run_vivado_timing_late.sh`.
- Vivado 2021.1, which is only used to place, to route, and to time.
- prjxray-db `virtex7/xc7vx485t/tilegrid.json`.

The steps below use the example names of `legend64_tip75`. `B` is `build/synthgui/legend64_tip75` and
`V` is `$B/vivado_place`.

## 1. Place and route with Vivado

```
vivado -mode batch -source synthgui/vivado_place.tcl -tclargs $B/legend64_vc707.edf synthgui/legend64_tip75_open.xdc $V
cd $V && vivado -mode batch -source <this dir>/vivado_route.tcl     # place.dcp -> route.dcp
```

`vivado_place.tcl` runs neither opt_design nor physical synthesis, so every cell keeps its mapper name.

## 2. Convert the checkpoints

Run these with `RAPIDWRIGHT_PATH=<json_drc-portable>/data`.

```
java -jar lib/rapidwright_dcp2xml.jar    $V/place.dcp $V/place.xml          # also writes place.edif
java -jar lib/rapidwright_dcp2routes.jar $V/route.dcp $V/route.routes       # "<net> TILE/src->TILE/dst" per pip
```

## 3. Make nextpnr's input files

```
match.py       $V/place.xml $B/legend64_vc707.json $V/place.match.preplaced
mkpre.py       $V/place.match.preplaced $B/legend64_vc707.json $V/place.preplaced
vivroutes2nx.py $V/route.routes tilegrid.json $V/route.vroutes
```

- `match.py` matches Vivado's cells to the netlist's cells by name, allowing for the renaming of registers,
  LUTRAM halves and phys_opt suffixes. It writes:
  - `<out>`: one `<cell>\t<site>/<bel>` line per matched cell.
  - `<out base>.routethru`: flip-flops that Vivado feeds through a LUT.
  - `<out base>.lutpins`: Vivado's pin assignment for each LUT, `<cell>\t<site>/<bel>\tI0:A2 I1:A3 ...`.

  The side files are named after `<out>`. Give `<out>` a name of its own so that `mkpre.py`'s output is not
  overwritten.
- `mkpre.py` keeps only the SLICE, RAMB36 and DSP48 places, and only where the bel suits the cell's type. The
  I/O and clocking are left to nextpnr's packer and the XDC.
- `vivroutes2nx.py` renames the pips to nextpnr's `X<grid_x>Y<grid_y>/<dst>/<src>` form. Vivado's EDIF renames most
  nets, so nextpnr identifies each net by what its route connects, not by its name.

## 4. Place and route with nextpnr, from Vivado's result

Add these options to the usual nextpnr command line (see `$B/vviv3/nextpnr.sh`), and leave out the hold fix
(Vivado's route is already free of hold violations):

```
-o preplaced=$V/place.preplaced -o preplaced-share=1 -o preplaced-why=why.txt -o ff-x-share-5ff=on
-o vivado-routes=$V/route.vroutes -o vivado-routes-why=vr_why.txt
-o lut-pins=$V/place.lutpins
```

- `lut-pins` moves each LUT's logical inputs onto the physical pins Vivado used. Without it, a route that Vivado
  ends on A6 cannot be matched, because the chipdb has no LUT permutation pip into or out of A6.
- `vivado-routes` binds each Vivado route to the net whose driver and loads it connects. It bridges the
  site-wire gaps with a short search, prunes branches that reach no sink, and leaves the rest to router2. It
  logs a summary of nets, pips, roots and sinks.
- `vivado-routes-strength` sets how firmly the routes are bound:
  - `strong` (the default) hands the routes to router2 as a starting point, and router2 may rip them up.
  - `locked` keeps them fixed.
- `vivado-routes-why` lists the routes that matched no net, with their roots, the drivers found for them and
  those drivers' load votes. Setting the environment variable `NPNR_VR_DBG=<net>` dumps the wires around one net.

## 5. Time the result with Vivado

```
source /opt/Xilinx/Vivado/2021.1/settings64.sh
TILEGRID=tilegrid.json bash <json_drc-portable>/tools/run_vivado_timing_late.sh \
    $B/vviv3/legend64_vc707_routed.json $B/vviv3/legend64_vc707.fasm $B/legend64_vc707.json legend64_vc707 \
    synthgui/legend64_tip75_timing.xdc $B/vtime/vviv3
```

The core clock is the line `CLOCK u_litedram.main_clkout1` (clk_sys). The `_late` script runs
report_route_status last: on these checkpoints it can crash Vivado after the timing has been written.

## Results so far (legend64_tip75, clk_sys, 75 MHz target)

| route | nextpnr Fmax | Vivado's timing of the same route |
|---|---|---|
| Vivado alone | - | 76.9 MHz |
| Vivado placement, nextpnr route (vimpjc) | 58.05 MHz | 61.9 MHz |
| Vivado placement and routes, strong (vviv) | 52.03 MHz | 59.1 MHz |

Before lut-pins, the import bound 60,804 nets and 1.07 M pips. 5,094 routes found no net, and 15,269 of 293,279
sinks were left to the router. In the final vviv route, 68% of the pips were Vivado's.
