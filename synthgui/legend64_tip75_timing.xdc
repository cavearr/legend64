# Timing constraints only (clocks and groups) for Vivado's timing of a nextpnr route of legend64_tip75
# (json_drc-portable tools/run_vivado_timing.sh); the same clocks as vivado_place.tcl
create_clock -name sys_clk_p -period 5.0 [get_ports sys_clk_p]
create_clock -name sgmii_refclk_p -period 8.0 [get_ports sgmii_refclk_p]
set gtx [get_cells -hierarchical -filter {REF_NAME == GTXE2_CHANNEL}]
create_clock -name eth_txout -period 16.0 [get_pins -of_objects $gtx -filter {REF_PIN_NAME == TXOUTCLK}]
create_clock -name eth_rxout -period 16.0 [get_pins -of_objects $gtx -filter {REF_PIN_NAME == RXOUTCLK}]
set mmcm [get_cells -hierarchical -filter {NAME =~ *u_mmcm && REF_NAME =~ MMCME2*}]
set core_clks [get_clocks -of_objects [get_pins -of_objects $mmcm -filter {REF_PIN_NAME =~ CLKOUT* || REF_PIN_NAME == CLKFBOUT}]]
set mem_clks {}
foreach c [get_clocks -include_generated_clocks sys_clk_p] { if {[lsearch -exact $core_clks $c] < 0} {lappend mem_clks $c} }
set_clock_groups -asynchronous -group $mem_clks -group $core_clks -group [get_clocks -include_generated_clocks eth_txout] -group [get_clocks -include_generated_clocks eth_rxout] -group [get_clocks sgmii_refclk_p]
set_false_path -to [get_ports {LED[*] UART_TX eth_rst_n}]
set_false_path -from [get_ports {GPIO_DIP_SW[*] GPIO_SW[*] UART_RX sys_rst}]
