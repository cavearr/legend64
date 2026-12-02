// SPDX-License-Identifier: Apache-2.0
// legend64_vc707: legend64 on the Xilinx VC707 with 1 GiB of DDR3 and SGMII Ethernet.
//
//   200 MHz board clock -> Xilinx memory interface (DDR3-1600, 200 MHz user clock)
//                          or LiteDRAM (DDR3-800, 100 MHz user clock)
//                       -> MMCM -> clk_sys (the core, 1 GHz / SYS_DIV) and clk_mac (125 MHz)
//
// The SGMII PHY/PCS and the byte-stream MAC (LiteEth's PHY, eth_mac_1g and what they use) come
// from synthgui's vc707_ethmin project, unmodified; legend_sgmii joins them.
// The SD card slot (SDCARD) is LiteX's SD host as on the Sonata: legend_sd.sv, at 0x4000_f000 beside the
// memory controller's registers, PLIC source 4, its DMA on the cache's device port after the Ethernet MAC's.
// legend_freq: the frequency of clk in hertz, measured against a reference clock of known
// frequency: a gate that turns over every eighth of a second of the reference is counted in clk.
// The result reads zero until the first whole gate has passed, and is good to +-8 Hz. Software
// reads it (the SoC's register 0x2000_0014), so nothing has to be told what the core clock is:
// a bitstream whose MMCM is reprogrammed still reports, and gives Linux, its true clock.
module legend_freq #(
    parameter int unsigned REF_HZ = 100_000_000
) (
    input  wire        ref_clk,
    input  wire        ref_rst,
    input  wire        clk,
    input  wire        rst,
    output reg  [31:0] hz
);
  reg [27:0] r_cnt;
  reg        gate;
  // ref_rst may come from another clock (the controller's reset, when the reference is the board's
  // 200 MHz): it is taken through two flip-flops here, and the constraints declare the crossing
  (* ASYNC_REG = "TRUE" *) reg [1:0] rrst_s = 2'b11;
  always @(posedge ref_clk) rrst_s <= {rrst_s[0], ref_rst};
  always @(posedge ref_clk) begin
    if (rrst_s[1]) begin
      r_cnt <= 28'd0; gate <= 1'b0;
    end else if (r_cnt == REF_HZ / 8 - 1) begin
      r_cnt <= 28'd0; gate <= !gate;
    end else r_cnt <= r_cnt + 28'd1;
  end
  (* ASYNC_REG = "TRUE" *) reg [2:0] g_s;
  reg [28:0] cnt;
  reg        seen;
  always @(posedge clk) begin
    g_s <= {g_s[1:0], gate};
    if (rst) begin
      g_s <= 3'b000; cnt <= 29'd0; seen <= 1'b0; hz <= 32'd0;
    end else if (g_s[2] != g_s[1]) begin
      if (seen) hz <= {cnt, 3'b000};
      seen <= 1'b1;
      cnt  <= 29'd1;
    end else cnt <= cnt + 29'd1;
  end
endmodule

module legend64_vc707 #(
    parameter real         SYS_DIV  = 20.0,
    parameter bit          LITEDRAM = 1'b0,    // 0: Xilinx memory interface, 1: LiteDRAM
    parameter int unsigned CLK_HZ   = 50_000_000,
    parameter logic [31:0] BUILD_ID = 32'h0,
    parameter              BOOT_HEX = "boot.hex",
    parameter int          CACHE_LINES_LOG2 = 10,
    parameter int          TLB_ENTRIES      = 8,
    parameter int          TX_IFG           = 12,    // Ethernet transmit inter-frame gap, bytes
    parameter bit          RECONFIG         = 1'b1,  // software can reload the FPGA from flash (ICAPE2)
    // The core on the memory controller's own clock (LiteDRAM only): no MMCM, no synchronisers
    // between cache and controller, and the DDR3 pins at four times the core clock whatever
    // that is -- changing the controller PLL's dividers changes both together. SYS_DIV is unused.
    parameter bit          SYNC_CLK         = 1'b0,
    parameter bit          RVV              = 1'b0,  // the vector extension (VLEN 128)
    parameter bit          DUAL_ISSUE       = 1'b0,  // the core takes two instructions a cycle (see legend64)
    parameter bit          LATE_ALU         = 1'b1,  // with DUAL_ISSUE: see legend64
    parameter bit          LINKED_MEM       = 1'b1,  // with DUAL_ISSUE: see legend64
    parameter bit          SDCARD           = 1'b1,  // the SD card slot (legend_sd.sv); 0: its pins are left alone
    parameter bit          SD_DET_HIGH      = 1'b1,  // SDIO_SDDET is high with a card in the slot (as it is on this board)
    parameter bit          SD_DEBUG         = 1'b0   // the switch register (0x2000_0004) reads the card's lines instead
) (
    input  wire        sys_clk_p,
    input  wire        sys_clk_n,
    input  wire        sys_rst,         // CPU_RESET button, active high
    output wire [7:0]  LED,
    input  wire [7:0]  GPIO_DIP_SW,
    input  wire [4:0]  GPIO_SW,
    input  wire        UART_RX,
    output wire        UART_TX,

    inout  wire [63:0] ddr3_dq,
    inout  wire [7:0]  ddr3_dqs_n,
    inout  wire [7:0]  ddr3_dqs_p,
    output wire [13:0] ddr3_addr,
    output wire [2:0]  ddr3_ba,
    output wire        ddr3_ras_n,
    output wire        ddr3_cas_n,
    output wire        ddr3_we_n,
    output wire        ddr3_reset_n,
    output wire [0:0]  ddr3_ck_p,
    output wire [0:0]  ddr3_ck_n,
    output wire [0:0]  ddr3_cke,
    output wire [0:0]  ddr3_cs_n,
    output wire [7:0]  ddr3_dm,
    output wire [0:0]  ddr3_odt,

    input  wire        sgmii_rxp,
    input  wire        sgmii_rxn,
    output wire        sgmii_txp,
    output wire        sgmii_txn,
    input  wire        sgmii_refclk_p,
    input  wire        sgmii_refclk_n,
    output wire        eth_rst_n,
    output wire        phy_mdc,         // the PHY's management interface (U50, at address 7)
    inout  wire        phy_mdio,

    // the configuration flash (linear BPI, 16 bits wide). The two address lines above these
    // belong to switch SW11, which picks one of four 32 MiB images.
    output wire [23:0] bpi_addr,        // bit n is flash pin A<n+1>
    inout  wire [15:0] bpi_dq,
    output wire        bpi_ce_n,
    output wire        bpi_oe_n,
    output wire        bpi_we_n,
    output wire        bpi_adv_n,

    // the SD card slot (J28, through the level shifter U65): native SD mode, four data lines
    output wire        sdio_clk,
    inout  wire        sdio_cmd,
    inout  wire [3:0]  sdio_dat,
    input  wire        sdio_det
);
  // ------------------------------------------------------------------ memory controller
  // Either the Xilinx memory interface (calibrates itself in hardware) or a LiteDRAM core
  // (fpga/litedram: the boot monitor initialises and levels it through its control port).
  // Both give a controller clock mem_clk, from which the system clocks are derived.
  wire         mem_clk, mem_rst, calib_done;
  wire         clk_ref200;   // the board's 200 MHz clock, where the controller does not hide it (LiteDRAM)
  wire         mem_req, mem_we, mem_ack;
  wire [23:0]  mem_addr;
  wire [511:0] mem_wdata, mem_rdata;
  // The register port at 0x4000_0000: the memory controller's registers (dcsr_*: LiteDRAM's, a handshake
  // into its clock), and in the last 4 KiB (0x4000_f000) the SD host's, which is on the core's clock. The
  // port's address is steady from before its request until after the answer, and a new request waits for
  // every acknowledge to have gone.
  wire         soc_dcsr_req, dcsr_we, dcsr_ack;
  wire [13:0]  dcsr_addr;
  wire [31:0]  dcsr_wdata, dcsr_rdata;
  wire         sd_sel   = SDCARD && dcsr_addr[13:10] == 4'b1111;
  wire         dcsr_req = soc_dcsr_req && !sd_sel;

  generate if (!LITEDRAM) begin : g_mig
    wire [27:0]  app_addr;
    wire [2:0]   app_cmd;
    wire         app_en, app_wdf_end, app_wdf_wren, app_rd_data_valid, app_rdy, app_wdf_rdy;
    wire [511:0] app_wdf_data, app_rd_data;
    wire [63:0]  app_wdf_mask;

    ddr3_mig u_mig (
        .ddr3_dq, .ddr3_dqs_n, .ddr3_dqs_p, .ddr3_addr, .ddr3_ba, .ddr3_ras_n, .ddr3_cas_n, .ddr3_we_n,
        .ddr3_reset_n, .ddr3_ck_p, .ddr3_ck_n, .ddr3_cke, .ddr3_cs_n, .ddr3_dm, .ddr3_odt,
        .sys_clk_p, .sys_clk_n,
        .app_addr, .app_cmd, .app_en, .app_wdf_data, .app_wdf_end, .app_wdf_mask, .app_wdf_wren,
        .app_rd_data, .app_rd_data_end(), .app_rd_data_valid, .app_rdy, .app_wdf_rdy,
        .app_sr_req(1'b0), .app_ref_req(1'b0), .app_zq_req(1'b0),
        .app_sr_active(), .app_ref_ack(), .app_zq_ack(),
        .ui_clk(mem_clk), .ui_clk_sync_rst(mem_rst), .init_calib_complete(calib_done), .device_temp(),
        .sys_rst
    );
    mig_line_adapter u_adapter (
        .ui_clk(mem_clk), .ui_rst(mem_rst),
        .req(mem_req), .we(mem_we), .line(mem_addr), .wdata(mem_wdata), .ack(mem_ack), .rdata(mem_rdata),
        .app_addr, .app_cmd, .app_en, .app_wdf_data, .app_wdf_end, .app_wdf_mask, .app_wdf_wren,
        .app_rd_data, .app_rd_data_valid, .app_rdy, .app_wdf_rdy
    );
    assign clk_ref200 = 1'b0;
    assign dcsr_ack   = dcsr_req;     // no controller registers
    assign dcsr_rdata = 32'h0;
  end else begin : g_ld
    wire         clk200, init_done;
    wire         cmd_valid, cmd_we, cmd_ready, wd_valid, wd_ready, rd_valid, rd_ready;
    wire [23:0]  cmd_addr;
    wire [511:0] wd_data, rd_data;
    wire [63:0]  wd_we;
    wire [29:0]  wb_adr;
    wire [31:0]  wb_dat_w, wb_dat_r;
    wire [3:0]   wb_sel;
    wire         wb_cyc, wb_stb, wb_we, wb_ack;

    IBUFDS u_ibuf_clk (.I(sys_clk_p), .IB(sys_clk_n), .O(clk200));
    assign clk_ref200 = clk200;
    litedram_core u_litedram (
        .clk(clk200), .rst(sys_rst), .pll_locked(), .user_clk(mem_clk), .user_rst(mem_rst),
        .init_done, .init_error(),
        .ddram_a(ddr3_addr), .ddram_ba(ddr3_ba), .ddram_ras_n(ddr3_ras_n), .ddram_cas_n(ddr3_cas_n),
        .ddram_we_n(ddr3_we_n), .ddram_cs_n(ddr3_cs_n), .ddram_dm(ddr3_dm), .ddram_dq(ddr3_dq),
        .ddram_dqs_p(ddr3_dqs_p), .ddram_dqs_n(ddr3_dqs_n), .ddram_clk_p(ddr3_ck_p), .ddram_clk_n(ddr3_ck_n),
        .ddram_cke(ddr3_cke), .ddram_odt(ddr3_odt), .ddram_reset_n(ddr3_reset_n),
        .user_port_native_0_cmd_valid(cmd_valid), .user_port_native_0_cmd_ready(cmd_ready),
        .user_port_native_0_cmd_we(cmd_we), .user_port_native_0_cmd_addr(cmd_addr),
        .user_port_native_0_wdata_valid(wd_valid), .user_port_native_0_wdata_ready(wd_ready),
        .user_port_native_0_wdata_we(wd_we), .user_port_native_0_wdata_data(wd_data),
        .user_port_native_0_rdata_valid(rd_valid), .user_port_native_0_rdata_ready(rd_ready),
        .user_port_native_0_rdata_data(rd_data),
        .wb_ctrl_adr(wb_adr), .wb_ctrl_dat_w(wb_dat_w), .wb_ctrl_dat_r(wb_dat_r), .wb_ctrl_sel(wb_sel),
        .wb_ctrl_cyc(wb_cyc), .wb_ctrl_stb(wb_stb), .wb_ctrl_we(wb_we), .wb_ctrl_ack(wb_ack),
        .wb_ctrl_err(), .wb_ctrl_cti(3'b000), .wb_ctrl_bte(2'b00)
    );
    litedram_line_adapter #(.SYNC(SYNC_CLK)) u_adapter (
        .clk(mem_clk), .rst(mem_rst),
        .req(mem_req), .we(mem_we), .line(mem_addr), .wdata(mem_wdata), .ack(mem_ack), .rdata(mem_rdata),
        .csr_req(dcsr_req), .csr_we(dcsr_we), .csr_addr(dcsr_addr), .csr_wdata(dcsr_wdata),
        .csr_ack(dcsr_ack), .csr_rdata(dcsr_rdata),
        .cmd_addr, .cmd_valid, .cmd_we, .cmd_ready,
        .wdata_data(wd_data), .wdata_we(wd_we), .wdata_valid(wd_valid), .wdata_ready(wd_ready),
        .rdata_data(rd_data), .rdata_valid(rd_valid), .rdata_ready(rd_ready),
        .wb_adr, .wb_dat_w, .wb_sel, .wb_cyc, .wb_stb, .wb_we, .wb_ack, .wb_dat_r
    );
    assign calib_done = init_done;    // set by the monitor when levelling has passed
  end endgenerate

  // ------------------------------------------------------------------ system clocks
  // (with SYNC_CLK nothing reads the MMCM and the tools remove it; it keeps its place and its
  // name here because the constraints and the re-clocking scripts find it by name)
  wire clk_sys, clk_sys_b, clk_mac, clk_fb, clk_sys_u, clk_mac_u, mmcm_locked, mmcm_locked_raw;
  assign clk_sys     = SYNC_CLK ? mem_clk : clk_sys_b;
  assign mmcm_locked = SYNC_CLK ? !mem_rst : mmcm_locked_raw;
  MMCME2_BASE #(
      .CLKIN1_PERIOD(LITEDRAM ? 10.000 : 5.000), .DIVCLK_DIVIDE(1),
      .CLKFBOUT_MULT_F(LITEDRAM ? 10.000 : 5.000),   // 1 GHz VCO from 100 or 200 MHz
      .CLKOUT0_DIVIDE_F(SYS_DIV), .CLKOUT1_DIVIDE(8)
  ) u_mmcm (
      .CLKIN1(mem_clk), .CLKFBIN(clk_fb), .CLKFBOUT(clk_fb), .CLKFBOUTB(),
      .CLKOUT0(clk_sys_u), .CLKOUT0B(), .CLKOUT1(clk_mac_u), .CLKOUT1B(), .CLKOUT2(), .CLKOUT2B(),
      .CLKOUT3(), .CLKOUT3B(), .CLKOUT4(), .CLKOUT5(), .CLKOUT6(),
      .LOCKED(mmcm_locked_raw), .PWRDWN(1'b0), .RST(mem_rst)
  );
  BUFG u_bufg_sys (.I(clk_sys_u), .O(clk_sys_b));
  BUFG u_bufg_mac (.I(clk_mac_u), .O(clk_mac));

  // reset and calibration status into the system clock
  (* ASYNC_REG = "TRUE" *) reg [3:0] rst_sync = 4'hf;
  (* ASYNC_REG = "TRUE" *) reg [1:0] calib_sync = 2'b00;
  always @(posedge clk_sys or negedge mmcm_locked)
    if (!mmcm_locked) rst_sync <= 4'hf;
    else              rst_sync <= {rst_sync[2:0], 1'b0};
  wire rst_sys   = rst_sync[3];
  always @(posedge clk_sys)
    if (rst_sys) calib_sync <= 2'b00;
    else         calib_sync <= {calib_sync[0], calib_done};
  wire ddr_ready = calib_sync[1];   // LED only when LITEDRAM: the core must run to get there

  // ------------------------------------------------------------------ Ethernet PHY and MAC
  wire [7:0]  rx_tdata, tx_tdata;
  wire        rx_tvalid, rx_tlast, rx_tuser, tx_tvalid, tx_tlast, tx_tready;
  wire [15:0] pcspma_status;

  wire eth_rx_clk, eth_rx_rst, eth_tx_clk, eth_tx_rst;
  wire [15:0] tx_pcs_frames;
  legend_sgmii #(.TX_IFG(8'(TX_IFG))) u_eth (
      .clk_int(clk_sys), .rst_int(rst_sys),
      .sgmii_rxp, .sgmii_rxn, .sgmii_txp, .sgmii_txn, .sgmii_refclk_p, .sgmii_refclk_n,
      .phy_reset_n(eth_rst_n),
      .tx_clk(eth_tx_clk), .tx_rst(eth_tx_rst),
      .tx_axis_tdata(tx_tdata), .tx_axis_tvalid(tx_tvalid), .tx_axis_tlast(tx_tlast), .tx_axis_tready(tx_tready),
      .tx_frames_out(tx_pcs_frames),
      .rx_clk(eth_rx_clk), .rx_rst(eth_rx_rst),
      .rx_axis_tdata(rx_tdata), .rx_axis_tvalid(rx_tvalid), .rx_axis_tlast(rx_tlast), .rx_axis_tuser(rx_tuser),
      .pcspma_status(pcspma_status)
  );

  // ------------------------------------------------------------------ the system
  wire [7:0]  soc_led;
  wire        mdio_o, mdio_oe, mdio_i;
  wire [15:0] fl_dq_i, fl_dq_o;
  wire        fl_dq_t, reconfig;
  // the core clock, measured against the memory controller's clock: the 200 MHz board clock
  // itself with the Xilinx interface, half of it with LiteDRAM
  // (on the controller's own clock that would measure the clock against itself: the board's
  // 200 MHz clock is the reference then)
  wire [31:0] clk_meas_hz;
  wire        freq_ref;
  generate if (SYNC_CLK) begin : g_fref
    BUFG u_bufg_ref (.I(clk_ref200), .O(freq_ref));
  end else begin : g_fmem
    assign freq_ref = mem_clk;
  end endgenerate
  legend_freq #(.REF_HZ((LITEDRAM && !SYNC_CLK) ? 100_000_000 : 200_000_000)) u_freq (
      .ref_clk(freq_ref), .ref_rst(mem_rst), .clk(clk_sys), .rst(rst_sys), .hz(clk_meas_hz));

  // ---- the SD card host (legend_sd.sv, as on the Sonata): registers at 0x4000_f000, interrupt PLIC source 4,
  // DMA on the SoC's device port into the cache. The card's clock is the core clock divided by 2 or more.
  wire [7:0]   dcsr_be;
  wire [63:0]  dcsr_wdata64, sd_q, sd_x_wdata, sd_x_rdata;
  wire         sd_ack, sd_irq, sd_x_req, sd_x_we, sd_x_gnt, sd_x_rvalid;
  wire [29:0]  sd_x_addr;
  wire [7:0]   sd_x_be;
  wire [12:0]  sd_dbg;       // SD_DEBUG, in the switch and button register: see g_sd
  generate if (SDCARD) begin : g_sd
    wire [3:0] sd_dat_o, sd_dat_i;
    wire       sd_cmd_o, sd_cmd_oe, sd_cmd_i, sd_dat_oe;
    legend_sd u_sd (
        .clk(clk_sys), .rst(rst_sys),
        .req(soc_dcsr_req && sd_sel), .we(dcsr_we), .addr(dcsr_addr[9:1]), .be(dcsr_be), .wdata(dcsr_wdata64),
        .ack(sd_ack), .rdata(sd_q), .irq(sd_irq),
        .x_req(sd_x_req), .x_we(sd_x_we), .x_addr(sd_x_addr), .x_wdata(sd_x_wdata), .x_be(sd_x_be),
        .x_gnt(sd_x_gnt), .x_rvalid(sd_x_rvalid), .x_rdata(sd_x_rdata),
        .sd_clk(sdio_clk), .sd_cmd_o(sd_cmd_o), .sd_cmd_oe(sd_cmd_oe), .sd_cmd_i(sd_cmd_i),
        .sd_dat_o(sd_dat_o), .sd_dat_oe(sd_dat_oe), .sd_dat_i(sd_dat_i), .sd_cd_n(sdio_det ^ SD_DET_HIGH));
    // the data lines are held high through CMD0 (legend_sd_cmd0.sv: the level shifter)
    wire       sd_hold;
    legend_sd_cmd0 u_cmd0 (.clk(clk_sys), .rst(rst_sys), .cmd_o(sd_cmd_o), .cmd_oe(sd_cmd_oe),
                           .dat_o(sd_dat_o), .dat_oe(sd_dat_oe), .hold(sd_hold));
    IOBUF u_iobuf_sdcmd (.IO(sdio_cmd), .I(sd_cmd_o), .T(!sd_cmd_oe), .O(sd_cmd_i));
    for (genvar si = 0; si < 4; si = si + 1) begin : g_sdd
      IOBUF u_iobuf (.IO(sdio_dat[si]), .I(sd_dat_o[si] || (sd_hold && !sd_dat_oe)), .T(!(sd_dat_oe || sd_hold)), .O(sd_dat_i[si]));
    end
    // SD_DEBUG: what the card's lines did since the host last began a command -- was the command line, was
    // DAT0 seen low while the host was not driving it, and how many card clocks there have been (the position
    // of the count's highest bit, 0..15)
    reg        dbg_cmd_low, dbg_dat_low, dbg_oe_q, dbg_clk_q, dbg_raw_low, dbg_doe;
    reg [15:0] dbg_clks;
    reg [3:0]  dbg_log;
    always @(posedge clk_sys) begin
      dbg_oe_q  <= sd_cmd_oe;
      dbg_clk_q <= sdio_clk;
      if (sd_cmd_oe && !dbg_oe_q) begin dbg_cmd_low <= 1'b0; dbg_dat_low <= 1'b0; dbg_clks <= 16'd0; dbg_raw_low <= 1'b0; dbg_doe <= 1'b0; end
      else begin
        if (!sd_cmd_oe && !sd_cmd_i) dbg_cmd_low <= 1'b1;
        if (!sd_dat_oe && !sd_hold && !sd_dat_i[0]) dbg_dat_low <= 1'b1;
        if (sd_dat_i != 4'hf) dbg_raw_low <= 1'b1;      // any data line low, whoever drove it
        if (sd_dat_oe) dbg_doe <= 1'b1;                 // the host drove the data lines
        if (sdio_clk && !dbg_clk_q && !(&dbg_clks)) dbg_clks <= dbg_clks + 16'd1;
      end
      dbg_log <= 4'd0;
      for (int i = 0; i < 16; i++) if (dbg_clks[i]) dbg_log <= 4'(i);
    end
    assign sd_dbg = {dbg_cmd_low, dbg_log, dbg_raw_low, dbg_doe, sd_cmd_i, sd_dat_i, dbg_dat_low};
  end else begin : g_nosd
    assign sd_dbg = 13'h0;
    assign sd_ack = 1'b0; assign sd_q = 64'h0; assign sd_irq = 1'b0;
    assign sd_x_req = 1'b0; assign sd_x_we = 1'b0; assign sd_x_addr = 30'h0; assign sd_x_wdata = 64'h0; assign sd_x_be = 8'h0;
    assign sdio_clk = 1'b0;
  end endgenerate
  legend64_soc #(.CLK_HZ(CLK_HZ), .BUILD_ID(BUILD_ID), .BOOT_HEX(BOOT_HEX),
                .CACHE_LINES_LOG2(CACHE_LINES_LOG2), .TLB_ENTRIES(TLB_ENTRIES),
                .UART_WAIT_MEASURED(1'b1), .MEM_SYNC(SYNC_CLK), .DUAL_ISSUE(DUAL_ISSUE),
                .LATE_ALU(LATE_ALU), .LINKED_MEM(LINKED_MEM), .RVV(RVV)) u_soc (
      .clk(clk_sys), .rst(rst_sys), .ddr_ready(ddr_ready || LITEDRAM), .ddr_soft(LITEDRAM),
      .clk_meas_hz,
      .mem_req, .mem_we, .mem_addr, .mem_wdata, .mem_ack, .mem_rdata,
      .dcsr_req(soc_dcsr_req), .dcsr_we, .dcsr_addr, .dcsr_wdata,
      .dcsr_ack(dcsr_ack || sd_ack), .dcsr_rdata(sd_sel ? sd_q[31:0] : dcsr_rdata),
      .dcsr_be, .dcsr_wdata64, .dcsr_wide(sd_sel), .dcsr_rdata_hi(sd_q[63:32]),
      .ext_irq(1'b0), .ext_irq2(sd_irq),
      .x_req(sd_x_req), .x_we(sd_x_we), .x_addr(sd_x_addr), .x_wdata(sd_x_wdata), .x_be(sd_x_be),
      .x_gnt(sd_x_gnt), .x_rvalid(sd_x_rvalid), .x_rdata(sd_x_rdata),
      .uart_tx(UART_TX), .uart_rx(UART_RX), .led(soc_led), .dip(SD_DEBUG ? sd_dbg[7:0] : GPIO_DIP_SW), .btn(SD_DEBUG ? sd_dbg[12:8] : GPIO_SW),
      .mac_clk(eth_rx_clk), .mac_rst(eth_rx_rst), .mac_tx_clk(eth_tx_clk), .mac_tx_rst(eth_tx_rst), .tx_pcs_frames,
      .rx_tdata, .rx_tvalid, .rx_tlast, .rx_tuser, .tx_tdata, .tx_tvalid, .tx_tlast, .tx_tready,
      .pcs_status(pcspma_status),
      .mdc(phy_mdc), .mdio_o(mdio_o), .mdio_oe(mdio_oe), .mdio_i(mdio_i),
      .fl_addr(bpi_addr), .fl_dq_i, .fl_dq_o, .fl_dq_t, .fl_ce_n(bpi_ce_n), .fl_oe_n(bpi_oe_n),
      .fl_we_n(bpi_we_n), .fl_adv_n(bpi_adv_n), .reconfig
  );

  // (an explicit buffer: the open flow's synthesis does not make one from a tristate assignment)
  IOBUF u_iobuf_mdio (.IO(phy_mdio), .I(mdio_o), .T(!mdio_oe), .O(mdio_i));
  genvar gi;
  generate
    for (gi = 0; gi < 16; gi = gi + 1) begin : g_dq
      IOBUF u_iobuf (.IO(bpi_dq[gi]), .I(fl_dq_o[gi]), .T(fl_dq_t), .O(fl_dq_i[gi]));
    end
    if (RECONFIG) begin : g_reconfig
      legend_reconfig u_reconfig (.clk(clk_sys), .rst(rst_sys), .go(reconfig));
    end
  endgenerate

  // LED7 heartbeat on the system clock, LED6 memory calibrated, LED5 Ethernet link, 4:0 software.
  // The heartbeat is held at zero until the clock generator reports lock, so a flashing LED7 says
  // both that the clock runs and that the system reset has been released.
  reg [24:0] hb;
  always @(posedge clk_sys or negedge mmcm_locked)
    if (!mmcm_locked) hb <= 25'd0;
    else              hb <= hb + 1'b1;
  assign LED = {hb[24], ddr_ready, pcspma_status[0], soc_led[4:0]};
endmodule
