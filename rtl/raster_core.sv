// Raster Core
// Copyright (c) 2026 Stavros Avramidis

`timescale 1ns / 1ns

import gpu_types_pkg::*;

/*
 *                                  Raster Core Block Diagram
 *   ┌───────────────────────────────────────────────────────────────────────────────────────┐
 *   │                                                         ┌──────────┐   ┌──────────┐   │
 *   │                                                    ┌───►│ Thread 0 │◄─►│ FB RAM 0 │◄──┼─► FB host port 0
 *   │ ┌───────────┐   ┌──────────┐   ┌──────────────┐    │    ├──────────┤   ├──────────┤   │
 * ──┼►│ URAM FIFO ├──►│ Frontend ├──►│ Orchestrator ├────┼───►│ Thread 1 │◄─►│ FB RAM 1 │◄──┼─► FB host port 1
 *   │ └───────────┘   └────▲─────┘   └──────┬───────┘    │    ├──────────┤   ├──────────┤   │
 *   │                      │      empty     │            ├───►│ Thread 2 │◄─►│ FB RAM 2 │◄──┼─► FB host port 2
 *   │                      └────────────────┘            │    ├──────────┤   ├──────────┤   │
 *   │                                                    └───►│ Thread 3 │◄─►│ FB RAM 3 │◄──┼─► FB host port 3
 *   │                                                         └────▲─────┘   └──────────┘   │
 *   │                                                     Texture LUT (shared)              │
 *   └───────────────────────────────────────────────────────────────────────────────────────┘
 *     APB: frontend, thread 0..3, texture LUT. Texture AXI: one read master per thread.
 *
 *
 * Clocks: the frontend runs on frontend_clk; the orchestrator, the threads and the frame buffers
 * run on thread_clk. The orchestrator's input FIFO crosses between the two, so they may be the
 * same clock or unrelated ones. Every APB slave runs on apb_clk and synchronises into its core
 * clock internally.
 *
 * Each thread owns one pixel of every 2x2 quad (thread = {y[0], x[0]}) and its own frame buffer
 * slice, addressed {quad_y, quad_x}. The thread reads and writes its slice through port 0 of the
 * frame buffer RAM; port 1 is the 64-bit host port, for clearing the tile and reading it back. A
 * host word holds the slice's pixels {a, 0} (low half) and {a, 1} (high half). The two ports are
 * not arbitrated (port 0 wins), so the host may use its port only while the core is idle. Host reads return data 4 cycles after fb_rd_en and hold it until the next read.
 * Texture reads leave through one AXI4 read master per thread; the texture descriptor table is
 * shared and read by all four threads.
 */
module raster_core (
    // * Clocks and resets * //
    input logic frontend_clk,
    input logic frontend_rst_n,
    input logic thread_clk,
    input logic thread_rst_n,
    input logic apb_clk,
    input logic apb_rst_n,

    // * Four samples a pixel: any clock, set between frames * //
    input logic antialias,

    // * The frontend keeps its output while high (any clock): the command processor's, during a
    // write-back, for the next tile's triangles * //
    input logic frontend_hold,

    // * Triangle input (frontend_clk) * //
    input  logic              valid_in,
    output logic              ready_out,
    input  frontend_data_in_t in_data,

    // * APB: frontend control and status * //
    input  logic [ 4:0] s_apb_frontend_PADDR,
    input  logic        s_apb_frontend_PSEL,
    input  logic        s_apb_frontend_PENABLE,
    output logic        s_apb_frontend_PREADY,
    input  logic        s_apb_frontend_PWRITE,
    input  logic [31:0] s_apb_frontend_PWDATA,
    output logic [31:0] s_apb_frontend_PRDATA,
    output logic        s_apb_frontend_PSLVERROR,

    // * APB: one register block per thread * //
    input  logic [NUM_OF_THREADS-1:0][ 7:0] s_apb_thread_PADDR,
    input  logic [NUM_OF_THREADS-1:0]       s_apb_thread_PSEL,
    input  logic [NUM_OF_THREADS-1:0]       s_apb_thread_PENABLE,
    output logic [NUM_OF_THREADS-1:0]       s_apb_thread_PREADY,
    input  logic [NUM_OF_THREADS-1:0]       s_apb_thread_PWRITE,
    input  logic [NUM_OF_THREADS-1:0][31:0] s_apb_thread_PWDATA,
    output logic [NUM_OF_THREADS-1:0][31:0] s_apb_thread_PRDATA,
    output logic [NUM_OF_THREADS-1:0]       s_apb_thread_PSLVERROR,

    // * APB: texture descriptor table * //
    input  logic [ 9:0] s_apb_lut_PADDR,
    input  logic        s_apb_lut_PSEL,
    input  logic        s_apb_lut_PENABLE,
    output logic        s_apb_lut_PREADY,
    input  logic        s_apb_lut_PWRITE,
    input  logic [31:0] s_apb_lut_PWDATA,
    output logic [31:0] s_apb_lut_PRDATA,
    output logic        s_apb_lut_PSLVERROR,

    // * Frame buffer host port, one slice per thread (thread_clk, only while the core is idle) * //
    input  logic [NUM_OF_THREADS-1:0]                          fb_wr_en,
    input  logic [NUM_OF_THREADS-1:0][PIXEL_ADDR_W_THREAD-2:0] fb_wr_addr,
    input  logic [NUM_OF_THREADS-1:0][                   63:0] fb_wr_data,
    input  logic [NUM_OF_THREADS-1:0]                          fb_rd_en,
    input  logic [NUM_OF_THREADS-1:0][PIXEL_ADDR_W_THREAD-2:0] fb_rd_addr,
    output logic [NUM_OF_THREADS-1:0][                   63:0] fb_rd_data,

    // * Texture memory, one AXI4 read master per thread (thread_clk) * //
    output logic [NUM_OF_THREADS-1:0][ 31:0] tex_m_axi_araddr,
    output logic [NUM_OF_THREADS-1:0][  7:0] tex_m_axi_arlen,
    output logic [NUM_OF_THREADS-1:0][  2:0] tex_m_axi_arsize,
    output logic [NUM_OF_THREADS-1:0][  1:0] tex_m_axi_arburst,
    output logic [NUM_OF_THREADS-1:0]        tex_m_axi_arvalid,
    input  logic [NUM_OF_THREADS-1:0]        tex_m_axi_arready,
    input  logic [NUM_OF_THREADS-1:0][127:0] tex_m_axi_rdata,
    input  logic [NUM_OF_THREADS-1:0][  1:0] tex_m_axi_rresp,
    input  logic [NUM_OF_THREADS-1:0]        tex_m_axi_rvalid,
    output logic [NUM_OF_THREADS-1:0]        tex_m_axi_rready,
    input  logic [NUM_OF_THREADS-1:0]        tex_m_axi_rlast,

    // * Status, raw, each in its own clock: the command processor captures and syncs it * //
    output logic                      frontend_empty,      // frontend_clk
    output logic                      orchestrator_empty,  // thread_clk
    output logic [NUM_OF_THREADS-1:0] thread_empty,        // thread_clk
    output logic [NUM_OF_THREADS-1:0] zbuf_ready           // thread_clk: low while clearing
);

  // The orchestrator and the texture table are built for exactly four threads.
  if (NUM_OF_THREADS != 4) begin : g_thread_count_check
    $error("raster_core requires NUM_OF_THREADS == 4");
  end

  //
  // Triangle input FIFO (frontend_clk)
  //

  // A URAM288 is 4K x 72: the 696-bit triangle takes 10 side by side, and any depth up to 4096
  // costs the same 10, so the FIFO uses all of it. The first output register is the URAM OREG, the
  // rest are fabric stages for the route from the URAM column. The frontend's input skid pops the
  // FIFO with its registered ready, so the URAM read enables come from a flop.
  localparam int InputFifoDepth = 4096;
  localparam int InputFifoOutputRegs = 3;

  logic [$bits(frontend_data_in_t)-1:0] input_fifo_data;
  logic [$clog2(InputFifoDepth):0] input_fifo_fill;
  logic input_fifo_full, input_fifo_empty, input_fifo_idle, frontend_ready;
  logic frontend_core_rst_n;  // hardware or frontend soft reset: queued triangles are dropped too

  assign ready_out = !input_fifo_full;

  sync_fifo #(
      .DATA_WIDTH ($bits(frontend_data_in_t)),
      .FIFO_DEPTH (InputFifoDepth),
      .RAM_STYLE  ("ultra"),
      .OUTPUT_REGS(InputFifoOutputRegs)
  ) u_input_fifo (
      .clk(frontend_clk),
      .rst_n(frontend_core_rst_n),
      .wr_en(valid_in),
      .data_i(in_data),
      .rd_en(frontend_ready),
      .data_o(input_fifo_data),
      .fill_cnt(input_fifo_fill),
      .fifo_full(input_fifo_full),
      .fifo_almost_full(),
      .fifo_empty(input_fifo_empty)
  );

  // Status bit 2 of the frontend. fill_cnt holds a triangle until the frontend takes it, and the
  // frontend counts it from then on (bit 0). Registered, so the flag crossing into the APB clock
  // comes from a single flop.
  always_ff @(posedge frontend_clk) input_fifo_idle <= input_fifo_fill == '0;

  //
  // Frontend
  //

  logic                  frontend_valid;
  logic                  orchestrator_ready;
  orchestrator_data_in_t frontend_data;

  // frontend_hold in this clock: nothing passes from the frontend to the orchestrator while high
  (* ASYNC_REG = "true" *) logic [1:0] frontend_hold_q;
  always_ff @(posedge frontend_clk) begin
    if (!frontend_rst_n) frontend_hold_q <= '0;
    else frontend_hold_q <= {frontend_hold_q[0], frontend_hold};
  end
  wire frontend_held = frontend_hold_q[1];

  raster_frontend u_frontend (
      .clk(frontend_clk),
      .rst_n(frontend_rst_n),
      .antialias(antialias),
      .apb_clk(apb_clk),
      .apb_rst_n(apb_rst_n),
      .s_apb_PADDR(s_apb_frontend_PADDR),
      .s_apb_PSEL(s_apb_frontend_PSEL),
      .s_apb_PENABLE(s_apb_frontend_PENABLE),
      .s_apb_PREADY(s_apb_frontend_PREADY),
      .s_apb_PWRITE(s_apb_frontend_PWRITE),
      .s_apb_PWDATA(s_apb_frontend_PWDATA),
      .s_apb_PRDATA(s_apb_frontend_PRDATA),
      .s_apb_PSLVERROR(s_apb_frontend_PSLVERROR),
      .valid_in(!input_fifo_empty),
      .ready_out(frontend_ready),
      .in_data(frontend_data_in_t'(input_fifo_data)),
      .ready_in(orchestrator_ready && !frontend_held),
      .valid_out(frontend_valid),
      .out_data(frontend_data),
      .orchestrator_empty(orchestrator_empty),
      .input_fifo_idle(input_fifo_idle),
      .core_empty(frontend_empty),  // also readable through the frontend status register
      .core_rst_n(frontend_core_rst_n)
  );

  //
  // Thread orchestrator
  //

  logic            thread_valid[4];
  logic            thread_ready[4];
  thread_data_in_t thread_data [4];

  thread_orchestrator u_orchestrator (
      .in_clk(frontend_clk),
      .in_rst_n(frontend_rst_n),
      .valid_in(frontend_valid && !frontend_held),
      .ready_out(orchestrator_ready),
      .in_data(frontend_data),
      .clk(thread_clk),
      .rst_n(thread_rst_n),
      .antialias(antialias),
      .ready_in(thread_ready),
      .valid_out(thread_valid),
      .out_data(thread_data),
      .empty(orchestrator_empty)
  );

  //
  // Texture descriptor table, one read port per thread
  //

  logic [ 6:0] lut_addr[4];
  logic [31:0] lut_base[4];
  logic [ 3:0] lut_size[4];

  ApbLutRam u_texture_lut (
      .clk(apb_clk),
      .resetn(apb_rst_n),
      .s_apb_PADDR(s_apb_lut_PADDR),
      .s_apb_PSEL(s_apb_lut_PSEL),
      .s_apb_PENABLE(s_apb_lut_PENABLE),
      .s_apb_PREADY(s_apb_lut_PREADY),
      .s_apb_PWRITE(s_apb_lut_PWRITE),
      .s_apb_PWDATA(s_apb_lut_PWDATA),
      .s_apb_PRDATA(s_apb_lut_PRDATA),
      .s_apb_PSLVERROR(s_apb_lut_PSLVERROR),
      .lut_0_data_addr(lut_addr[0]),
      .lut_0_base(lut_base[0]),
      .lut_0_size(lut_size[0]),
      .lut_1_data_addr(lut_addr[1]),
      .lut_1_base(lut_base[1]),
      .lut_1_size(lut_size[1]),
      .lut_2_data_addr(lut_addr[2]),
      .lut_2_base(lut_base[2]),
      .lut_2_size(lut_size[2]),
      .lut_3_data_addr(lut_addr[3]),
      .lut_3_base(lut_base[3]),
      .lut_3_size(lut_size[3])
  );

  //
  // Threads, each with its frame buffer slice
  //

  for (genvar lane = 0; lane < 4; lane++) begin : g_thread
    logic [                   31:0] thread_fb_color;
    logic [PIXEL_ADDR_W_THREAD-1:0] thread_fb_addr;
    logic                           thread_fb_we;
    logic                           thread_fb_rd_en;
    logic [PIXEL_ADDR_W_THREAD-1:0] thread_fb_rd_addr;
    logic [                   31:0] thread_fb_rd_color;

    thread u_thread (
        .clk(thread_clk),
        .rst_n(thread_rst_n),
        .valid_in(thread_valid[lane]),
        .ready_out(thread_ready[lane]),
        .in_data(thread_data[lane]),
        .empty(thread_empty[lane]),  // also readable through the thread's busy register
        .out_fb_color(thread_fb_color),
        .out_fb_addr(thread_fb_addr),
        .out_fb_valid(),  // out_fb_we already excludes fragments that fail the depth test
        .out_fb_we(thread_fb_we),
        .out_fb_rd_en(thread_fb_rd_en),
        .out_fb_rd_addr(thread_fb_rd_addr),
        .in_fb_rd_color(thread_fb_rd_color),
        .apb_clk(apb_clk),
        .apb_rst_n(apb_rst_n),
        .s_apb_PADDR(s_apb_thread_PADDR[lane]),
        .s_apb_PSEL(s_apb_thread_PSEL[lane]),
        .s_apb_PENABLE(s_apb_thread_PENABLE[lane]),
        .s_apb_PREADY(s_apb_thread_PREADY[lane]),
        .s_apb_PWRITE(s_apb_thread_PWRITE[lane]),
        .s_apb_PWDATA(s_apb_thread_PWDATA[lane]),
        .s_apb_PRDATA(s_apb_thread_PRDATA[lane]),
        .s_apb_PSLVERROR(s_apb_thread_PSLVERROR[lane]),
        .zbuf_ready(zbuf_ready[lane]),  // also readable through its z-buffer clear register
        .tex_m_axi_araddr(tex_m_axi_araddr[lane]),
        .tex_m_axi_arlen(tex_m_axi_arlen[lane]),
        .tex_m_axi_arsize(tex_m_axi_arsize[lane]),
        .tex_m_axi_arburst(tex_m_axi_arburst[lane]),
        .tex_m_axi_arvalid(tex_m_axi_arvalid[lane]),
        .tex_m_axi_arready(tex_m_axi_arready[lane]),
        .tex_m_axi_rdata(tex_m_axi_rdata[lane]),
        .tex_m_axi_rresp(tex_m_axi_rresp[lane]),
        .tex_m_axi_rvalid(tex_m_axi_rvalid[lane]),
        .tex_m_axi_rready(tex_m_axi_rready[lane]),
        .tex_m_axi_rlast(tex_m_axi_rlast[lane]),
        .lut_addr(lut_addr[lane]),
        .lut_base(lut_base[lane]),
        .lut_size(lut_size[lane])
    );

    // Reads return 4 cycles after the request, the thread's FRAME_BUFFER_READ_LATECNY.
    frame_buffer_ram #(
        .ADDR_WIDTH(PIXEL_ADDR_W_THREAD)
    ) u_frame_buffer (
        .clk(thread_clk),
        .rst_n(thread_rst_n),
        // Port 0: the thread's blend writes and destination reads
        .w0_en(thread_fb_we),
        .w0_addr(thread_fb_addr),
        .w0_din(thread_fb_color),
        .r0_en(thread_fb_rd_en),
        .r0_addr(thread_fb_rd_addr),
        .r0_dout(thread_fb_rd_color),
        // Port 1: host
        .w1_en(fb_wr_en[lane]),
        .w1_addr(fb_wr_addr[lane]),
        .w1_din(fb_wr_data[lane]),
        .r1_en(fb_rd_en[lane]),
        .r1_addr(fb_rd_addr[lane]),
        .r1_dout(fb_rd_data[lane])
    );
  end

endmodule
