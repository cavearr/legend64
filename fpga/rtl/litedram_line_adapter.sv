// SPDX-License-Identifier: Apache-2.0
// litedram_line_adapter: the cache's line handshake (two-phase) and the SoC's controller-register handshake
// onto a LiteDRAM core's native user port (512-bit data: one cache line per command) and its
// Wishbone control port. Runs on the controller's clock; both requests come from the system
// clock domain as held-steady levels and are synchronised here.
module litedram_line_adapter #(
    parameter int LINE_BITS = 24,
    parameter bit SYNC      = 1'b0   // the cache is on this clock: its request needs no synchroniser
) (
    input  logic                 clk,
    input  logic                 rst,

    // cache line port
    input  logic                 req,        // asynchronous; each change of level is a request
    input  logic                 we,
    input  logic [LINE_BITS-1:0] line,
    input  logic [511:0]         wdata,
    output logic                 ack,
    output logic [511:0]         rdata,

    // controller register port
    input  logic                 csr_req,    // asynchronous, level
    input  logic                 csr_we,
    input  logic [13:0]          csr_addr,   // word index
    input  logic [31:0]          csr_wdata,
    output logic                 csr_ack,
    output logic [31:0]          csr_rdata,

    // LiteDRAM native port
    output logic [LINE_BITS-1:0] cmd_addr,
    output logic                 cmd_valid,
    output logic                 cmd_we,
    input  logic                 cmd_ready,
    output logic [511:0]         wdata_data,
    output logic [63:0]          wdata_we,
    output logic                 wdata_valid,
    input  logic                 wdata_ready,
    input  logic [511:0]         rdata_data,
    input  logic                 rdata_valid,
    output logic                 rdata_ready,

    // LiteDRAM Wishbone control port
    output logic [29:0]          wb_adr,
    output logic [31:0]          wb_dat_w,
    output logic [3:0]           wb_sel,
    output logic                 wb_cyc,
    output logic                 wb_stb,
    output logic                 wb_we,
    input  logic                 wb_ack,
    input  logic [31:0]          wb_dat_r
);
  // ------------------------------------------------------------------ line port
  // A request is a change of level of req, the answer a change of level of ack (see legend_cache).
  // A write is answered as soon as its line is in the buffer here and goes to the controller
  // behind that: the cache, which writes a modified line only to read another into its place,
  // gets on with the read. The controller is given the write's command before any later read's,
  // and it keeps the commands for one bank in order, so a later read of the same line finds it.
  (* ASYNC_REG = "TRUE" *) logic [1:0] req_s;
  logic                 req_seen, new_req;
  logic                 wb_valid, wb_cmd_done, wb_wd_done, wb_cmd_now;
  logic [LINE_BITS-1:0] wb_line, rd_line;
  logic [511:0]         wb_data;
  typedef enum logic [1:0] {A_IDLE, A_RCMD, A_RWAIT} astate_e;
  astate_e state;

  logic req_now;
  assign req_now     = SYNC ? req : req_s[1];
  assign new_req     = req_now != req_seen;
  assign wb_cmd_now  = wb_valid && !wb_cmd_done;
  assign cmd_valid   = wb_cmd_now || state == A_RCMD;
  assign cmd_we      = wb_cmd_now;
  assign cmd_addr    = wb_cmd_now ? wb_line : rd_line;
  assign wdata_valid = wb_valid && !wb_wd_done;
  assign wdata_data  = wb_data;
  assign wdata_we    = '1;
  assign rdata_ready = 1'b1;

  always_ff @(posedge clk) begin
    req_s <= {req_s[0], req};
    if (rst) begin
      state <= A_IDLE; ack <= 1'b0;
      req_seen <= req_now;          // whatever level the request line is at is not a request
      wb_valid <= 1'b0; wb_cmd_done <= 1'b0; wb_wd_done <= 1'b0;
      // (the lines and the data have no reset: wb_valid, the state and ack say when they count,
      // and the reset would be a net to more than a thousand registers)
    end else begin
      // the buffered write drains whatever else is going on
      if (wb_cmd_now && cmd_ready) wb_cmd_done <= 1'b1;
      if (wdata_valid && wdata_ready) wb_wd_done <= 1'b1;
      if (wb_valid && (wb_cmd_done || cmd_ready) && (wb_wd_done || wdata_ready)) wb_valid <= 1'b0;
      unique case (state)
        A_IDLE: if (new_req) begin
          if (!we) begin
            req_seen <= req_now;
            rd_line  <= line;
            state    <= A_RCMD;
          end else if (!wb_valid) begin
            req_seen <= req_now;
            wb_line  <= line; wb_data <= wdata;
            wb_valid <= 1'b1; wb_cmd_done <= 1'b0; wb_wd_done <= 1'b0;
            ack      <= !ack;
          end
        end
        A_RCMD: if (!wb_cmd_now && cmd_ready) state <= A_RWAIT;
        A_RWAIT: if (rdata_valid) begin
          rdata <= rdata_data;
          ack   <= !ack;
          state <= A_IDLE;
        end
        default: state <= A_IDLE;
      endcase
    end
  end

  // ------------------------------------------------------------------ register port
  (* ASYNC_REG = "TRUE" *) logic [1:0] creq_s;
  logic c_busy;

  assign wb_adr   = {16'b0, csr_addr};
  assign wb_dat_w = csr_wdata;
  assign wb_sel   = 4'hf;
  assign wb_we    = csr_we;
  assign wb_cyc   = c_busy;
  assign wb_stb   = c_busy;

  always_ff @(posedge clk) begin
    creq_s <= {creq_s[0], csr_req};
    if (rst) begin
      c_busy <= 1'b0; csr_ack <= 1'b0; creq_s <= '0;
    end else if (c_busy) begin
      if (wb_ack) begin c_busy <= 1'b0; csr_ack <= 1'b1; csr_rdata <= wb_dat_r; end
    end else if (csr_ack) begin
      if (!creq_s[1]) csr_ack <= 1'b0;
    end else if (creq_s[1]) c_busy <= 1'b1;
  end
endmodule
