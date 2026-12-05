#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""LiteDRAM's generator with the delay lines' 200 MHz reference taken from the board's clock itself.

litedram.gen has the controller's PLL make the reference (iodelay_clk_freq) beside the system clock and four
times it, so only system clocks that share a VCO frequency with 200 MHz can be had (70, 75, 80, 83.3, 87.5, 90,
100 MHz from the VC707's 200 MHz). Where the input clock is already the reference's frequency
(input_clk_freq == iodelay_clk_freq) this takes it from the input through a buffer and leaves the PLL to the
memory's clocks alone: any system clock the PLL can make. Usage is litedram.gen's:
    gen_free.py vc707_95.yml --output-dir build95 --no-compile-software --csr-csv build95/csr.csv --csr-json build95/csr.json
"""
from migen import ClockDomain, Instance, Signal
from migen.genlib.resetsync import AsyncResetSynchronizer
from litex.gen import LiteXModule
from litex.soc.cores.clock import S7PLL, S7IDELAYCTRL
import litedram.gen as gen

class S7CRGFreeRef(LiteXModule):
    def __init__(self, platform, core_config):
        assert core_config["memtype"] == "DDR3"
        assert core_config["input_clk_freq"] == core_config["iodelay_clk_freq"]
        self.rst = Signal()
        self.cd_sys       = ClockDomain()
        self.cd_sys4x     = ClockDomain(reset_less=True)
        self.cd_sys4x_dqs = ClockDomain(reset_less=True)
        self.cd_iodelay   = ClockDomain()
        clk = platform.request("clk")
        rst = platform.request("rst")
        self.pll = pll = S7PLL(speedgrade=core_config["speedgrade"])
        self.comb += pll.reset.eq(rst | self.rst)
        pll.register_clkin(clk, core_config["input_clk_freq"])
        pll.create_clkout(self.cd_sys,       core_config["sys_clk_freq"])
        pll.create_clkout(self.cd_sys4x,     4*core_config["sys_clk_freq"])
        pll.create_clkout(self.cd_sys4x_dqs, 4*core_config["sys_clk_freq"], phase=90)
        self.comb += platform.request("pll_locked").eq(pll.locked)
        # the reference: the input clock, buffered; its domain leaves reset when the PLL has locked
        self.specials += Instance("BUFG", i_I=clk, o_O=self.cd_iodelay.clk)
        self.specials += AsyncResetSynchronizer(self.cd_iodelay, ~pll.locked | rst | self.rst)
        self.idelayctrl = S7IDELAYCTRL(self.cd_iodelay)

gen.LiteDRAMS7DDRPHYCRG = S7CRGFreeRef
if __name__ == "__main__":
    gen.main()
