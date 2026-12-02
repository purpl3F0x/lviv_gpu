`timescale 1ns / 1ns

import gpu_types_pkg::*;

/*
 *               Orchestrator Block Diagram
 *  ┌──────────────────────────────────────────────────┐
 *  │                                                  │
 *  │                  ┌───fsm─────┐      ┌───────────┐│
 *  │               ┌──►Interpolate┼───┬─►│thread fifo┼┼►
 *  │┌─────────────┐│  └───────────┘   │  └───────────┘│
 * ─┼►In-FIFO (CDC)┼┤              join├─►    ...     ─┼►
 *  │└─────────────┘│  ┌───────────┐   ├─►    ...     ─┼►
 *  │               └──►Delay Data ┼───┴─►    ...     ─┼►
 *  │                  └───────────┘                   │
 *  └──────────────────────────────────────────────────┘
 */

module thread_orchestrator (
    // Frontend side
    input logic in_clk,
    input logic in_rst_n,
    input logic valid_in,
    output logic ready_out,
    input orchestrator_data_in_t in_data,

    // Orchestrator and thread side
    input logic clk,
    input logic rst_n,
    input logic antialias,  // four samples a pixel; any clock, set between frames
    input logic ready_in[4],
    output logic valid_out[4],
    output thread_data_in_t out_data[4],

    // Status: will route to APB through the frontend
    output logic empty
);

  localparam int AccumulatorLatency = 4;
  localparam int EdgeRegLatency = 1;  // fabric register between the DSP P output and the converter
  localparam int ConverterLatency = 7;
  localparam int PipeLatency = AccumulatorLatency + EdgeRegLatency + ConverterLatency;
  localparam int InFifoDepth = 32;  // On US+ any less than 32 wastes resources
  localparam int ThreadFifoDepth = 32;

  // Group operations of the snake traversal.
  localparam logic [1:0] Load = 2'd0,  // first group of a triangle: init + lane offset
  Add = 2'd1,  // step right or down
  Sub = 2'd2;  // step left

  // Thread token fields that do not come from the DSPs; they travel beside the DSP pipeline.
  typedef struct packed {
    logic [PIXEL_ADDR_W_THREAD-1:0] addr;
    logic [7:0] tex_id;
    texture_address_mode_t texture_mode_u;
    texture_address_mode_t texture_mode_v;
    fragment_op_t texture_function;
    blend_op_t sfactor_op;
    blend_op_t dfactor_op;
    depth_func_t depth_func;
    float_t inv_area;
    fx_5_13_t v0_u, v0_v, v1_u, v1_v, v2_u, v2_v;
    float_t v0_w, v0_z, v1_w, v1_z, v2_w, v2_z;
    color_argb_t v0_color, v1_color, v2_color;
  } passthrough_t;


  //
  // Input FIFO (frontend clock to orchestrator clock)
  //

  logic [$bits(orchestrator_data_in_t)-1:0] fifo_bits, triangle_bits;
  orchestrator_data_in_t triangle;
  logic in_empty, head_ready, triangle_valid, triangle_pop, in_full;

  async_fifo #(
      .DATA_WIDTH($bits(orchestrator_data_in_t)),
      .FIFO_DEPTH(InFifoDepth)
  ) u_in_fifo (
      .clk(in_clk),
      .rst_n(in_rst_n),
      .wr_en(valid_in),
      .data_i(in_data),
      .fifo_full(in_full),
      .fifo_almost_full(),
      .fill_cnt(),
      .rd_clk(clk),
      .rd_rst_n(rst_n),
      .rd_en(head_ready),
      .data_o(fifo_bits),
      .rd_fill_cnt(),
      .fifo_empty(in_empty)
  );

  // The FIFO's read side sits next to its LUTRAM, which can be far from the traversal. This skid
  // gives the placer a register stage next to the traversal: the FIFO's empty flag and data only
  // reach its control flops and data registers, and its registered ready pops the FIFO.
  // m_axis_tdata holds the head triangle until its last group issues, then the next one follows.
  axis_skid_buffer #(
      .WIDTH($bits(orchestrator_data_in_t))
  ) u_head_skid (
      .aclk(clk),
      .aresetn(rst_n),
      .s_axis_tdata(fifo_bits),
      .s_axis_tvalid(!in_empty),
      .s_axis_tready(head_ready),
      .m_axis_tdata(triangle_bits),
      .m_axis_tvalid(triangle_valid),
      .m_axis_tready(triangle_pop)
  );

  assign ready_out = !in_full;
  assign triangle = orchestrator_data_in_t'(triangle_bits);

  //
  // Snake traversal
  //

  (*max_fanout=250*) logic advance;

  logic issue, issue_last, issue_down;
  logic [1:0] issue_op;
  logic busy, dir_right, dir_right_q, step_down_q, last_q;
  logic [1:0] step_op_q;
  logic [TILE_ADDR_X-1:0] issue_x, pixel_x, cols_left, cols_left_q;
  logic [TILE_ADDR_Y-1:0] issue_y, pixel_y, rows_left, rows_left_q;

  // busy: the head triangle's first group has issued; the registers describe its next group.
  // Otherwise the group this cycle is the head triangle's first one, loaded straight from data_o.
  always_comb begin
    if (busy) begin
      issue_x = pixel_x;
      issue_y = pixel_y;
      issue_op = step_op_q;
      issue_down = step_down_q;
      issue_last = last_q;
      cols_left = cols_left_q;
      rows_left = rows_left_q;
      dir_right = dir_right_q;
    end else begin
      issue_x = triangle.minX_local;
      issue_y = triangle.minY_local;
      issue_op = Load;
      issue_down = 1'b0;
      issue_last = triangle.single_group;
      cols_left = triangle.width;
      rows_left = triangle.height;
      dir_right = 1'b1;
    end
  end

  assign issue = advance && triangle_valid;
  assign triangle_pop = issue && issue_last;

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      busy <= 1'b0;
      pixel_x <= '0;
      pixel_y <= '0;
      cols_left_q <= '0;
      rows_left_q <= '0;
      dir_right_q <= 1'b1;
      step_op_q <= Add;
      step_down_q <= 1'b0;
      last_q <= 1'b0;
    end else if (issue) begin
      busy <= !issue_last;
      if (cols_left != 0) begin
        pixel_x <= dir_right ? issue_x + TILE_ADDR_X'(1) : issue_x - TILE_ADDR_X'(1);
        pixel_y <= issue_y;
        cols_left_q <= cols_left - TILE_ADDR_X'(1);
        rows_left_q <= rows_left;
        dir_right_q <= dir_right;
        step_op_q <= dir_right ? Add : Sub;
        step_down_q <= 1'b0;
        last_q <= cols_left == TILE_ADDR_X'(1) && rows_left == 0;
      end else begin
        pixel_x <= issue_x;
        pixel_y <= issue_y + TILE_ADDR_Y'(1);
        cols_left_q <= triangle.width;
        rows_left_q <= rows_left - TILE_ADDR_Y'(1);
        dir_right_q <= !dir_right;
        step_op_q <= Add;
        step_down_q <= 1'b1;
        last_q <= triangle.width == 0 && rows_left == TILE_ADDR_Y'(1);
      end
    end
  end

  //
  // Edge accumulators
  //

  // edge = init + (x * dx + y * dy) * 1024: the DSP multiplier aligns the 14.10 deltas to 28.20,
  // and the pre-adder picks the delta term from A = dx and D = dy through INMODE.
  localparam logic [4:0] InmodeZero = 5'b00010,  // A gated, D off: 0
  InmodeA = 5'b00000,  // dx
  InmodeNegA = 5'b01000,  // D off, D - A: -dx
  InmodeD = 5'b00110,  // A gated, D on: dy
  InmodeAD = 5'b00100,  // dx + dy
  InmodeDSubA = 5'b01100;  // dy - dx

  // On load each lane adds its pixel's offset inside the 2x2 group (lane = {ly, lx}).
  // A function, not an array parameter: Icarus supports neither packed nor unpacked ones.
  function automatic logic [4:0] load_inmode(input int lane_idx);
    case (lane_idx)
      0: return InmodeZero;
      1: return InmodeA;
      2: return InmodeD;
      default: return InmodeAD;
    endcase
  endfunction
  // With four samples a pixel the lanes take one pixel's: the 2x2 grid turned by atan(1/2), at
  // (0.375, 0.125), (0.875, 0.375), (0.125, 0.625) and (0.625, 0.875) in it, each along one of
  // the pre-adder's directions from the frontend's point, (0.125, 0.375).
  function automatic logic [4:0] sample_inmode(input int lane_idx);
    case (lane_idx)
      0: return InmodeDSubA;
      1: return InmodeA;
      2: return InmodeD;
      default: return InmodeAD;
    endcase
  endfunction

  function automatic logic signed [17:0] sample_scale(input int lane_idx);
    case (lane_idx)
      0: return -18'sd256;  // 0.25 dx - 0.25 dy
      1: return 18'sd768;  // 0.75 dx
      2: return 18'sd256;  // 0.25 dy
      default: return 18'sd512;  // 0.5 dx + 0.5 dy
    endcase
  endfunction

  (* ASYNC_REG = "true" *) logic [1:0] antialias_q;
  logic aa;
  always_ff @(posedge clk) antialias_q <= {antialias_q[0], antialias};
  assign aa = antialias_q[1];

  // A group step moves two pixels; one with four samples a pixel.
  localparam logic signed [17:0] LoadScale = 18'sd1024, StepScale = 18'sd2048;
  localparam logic signed [17:0] SampleStepScale = 18'sd1024;

  fx_28_20_t init[3], edges[4][3], edges_q[4][3];
  fx_28_20_t init_q[2][3];
  fx_14_10_t dx[3], dy[3];
  logic [4:0] step_inmode;
  logic [1:0] load_q;
  logic [3:0][2:0][31:0] results;

  assign init = '{triangle.init_e0, triangle.init_e1, triangle.init_e2};
  assign dx   = '{triangle.e0_dx, triangle.e1_dx, triangle.e2_dx};
  assign dy   = '{triangle.e0_dy, triangle.e1_dy, triangle.e2_dy};

  // Right adds dx, left subtracts it, down adds dy.
  always_comb begin
    if (issue_down) step_inmode = InmodeD;
    else if (issue_op == Sub) step_inmode = InmodeNegA;
    else step_inmode = InmodeA;
  end

  // init and the load select enter at the DSP's ALU stage, two advancing cycles after issue.
  // Shared by the four lanes. Copied per element: Icarus does not support whole-array assignment.
  always_ff @(posedge clk) begin
    if (advance) begin
      for (int e = 0; e < 3; e++) begin
        init_q[0][e] <= init[e];
        init_q[1][e] <= init_q[0][e];
      end
      load_q <= {load_q[0], issue_op == Load};
    end
  end

  logic [PipeLatency-1:0] valid_pipe;

  always_ff @(posedge clk) begin
    if (!rst_n) valid_pipe <= '0;
    else if (advance) valid_pipe <= {valid_pipe[PipeLatency-2:0], issue};
  end

  for (genvar lane = 0; lane < 4; lane++) begin : g_lane
    // Evaluated here, not in the port list: Icarus loses the genvar after a call there.
    localparam logic [4:0] LaneLoadInmode = load_inmode(lane), LaneSampleInmode = sample_inmode(lane);
    localparam logic signed [17:0] LaneSampleScale = sample_scale(lane);

    for (genvar edge_idx = 0; edge_idx < 3; edge_idx++) begin : g_edge
      orchestrator_alu u_alu (
          .clk(clk),
          .clken(advance),
          .a(dx[edge_idx]),
          .d(dy[edge_idx]),
          .b(issue_op == Load ? (aa ? LaneSampleScale : LoadScale) : (aa ? SampleStepScale : StepScale)),
          .inmode(issue_op == Load ? (aa ? LaneSampleInmode : LaneLoadInmode) : step_inmode),
          .c(init_q[1][edge_idx]),
          .load(load_q[1]),
          .result(edges[lane][edge_idx])
      );

      // The DSP's P output only reaches this register, so the route into the converter's fabric
      // logic starts from a flop the placer can put next to it.
      always_ff @(posedge clk) begin
        if (advance) edges_q[lane][edge_idx] <= edges[lane][edge_idx];
      end

      fx28_20_to_fp32 #(
          .LATENCY(ConverterLatency)
      ) u_converter (
          .aclk(clk),
          .aclken(advance),
          .s_axis_a_tvalid(valid_pipe[AccumulatorLatency+EdgeRegLatency-1]),
          .s_axis_a_tdata(edges_q[lane][edge_idx]),
          .m_axis_result_tvalid(),
          .m_axis_result_tdata(results[lane][edge_idx])
      );
    end
  end

  //
  // Passthrough delay line
  //

  // 1 registers delay_in before the LUTRAM (same latency, one RAM entry fewer).
  localparam int DelayInReg = 1;

  passthrough_t delay_in, delay_out;

  always_comb begin
    delay_in.addr = {issue_y, issue_x};
    delay_in.tex_id = triangle.tex_id;
    delay_in.texture_mode_u = triangle.texture_mode_u;
    delay_in.texture_mode_v = triangle.texture_mode_v;
    delay_in.texture_function = triangle.texture_function;
    delay_in.sfactor_op = triangle.sfactor_op;
    delay_in.dfactor_op = triangle.dfactor_op;
    delay_in.depth_func = triangle.depth_func;
    delay_in.inv_area = triangle.inv_area;
    delay_in.v0_u = triangle.v0_u;
    delay_in.v0_v = triangle.v0_v;
    delay_in.v1_u = triangle.v1_u;
    delay_in.v1_v = triangle.v1_v;
    delay_in.v2_u = triangle.v2_u;
    delay_in.v2_v = triangle.v2_v;
    delay_in.v0_w = triangle.v0_w;
    delay_in.v0_z = triangle.v0_z;
    delay_in.v1_w = triangle.v1_w;
    delay_in.v1_z = triangle.v1_z;
    delay_in.v2_w = triangle.v2_w;
    delay_in.v2_z = triangle.v2_z;
    delay_in.v0_color = triangle.v0_color;
    delay_in.v1_color = triangle.v1_color;
    delay_in.v2_color = triangle.v2_color;
  end

  // Written every advancing cycle so it stays aligned with the DSP and converter pipeline:
  // a group leaves PipeLatency advancing cycles after issue, together with its converter results.
  delay_pipe_fifo #(
      .WIDTH ($bits(passthrough_t)),
      .STAGES(PipeLatency),
      .IN_REG(DelayInReg)
  ) u_passthrough_delay (
      .clk(clk),
      .rst_n(rst_n),
      .clken(advance),
      .data_in(delay_in),
      .data_out(delay_out)
  );

  //
  // Thread FIFOs
  //

  logic [3:0] fifo_almost_full;
  logic [3:0][$clog2(ThreadFifoDepth):0] thread_fill;
  logic out_fire;

  assign out_fire = valid_pipe[PipeLatency-1] && advance;

  // Registered one cycle early off almost-full, so the write in the next cycle always has room.
  always_ff @(posedge clk) begin
    if (!rst_n) advance <= 1'b0;
    else advance <= !(|fifo_almost_full);
  end

  for (genvar lane = 0; lane < 4; lane++) begin : g_thread_fifo
    logic fifo_empty;
    logic [$bits(thread_data_in_t)-1:0] rdata;
    // One struct per lane: Icarus cannot write fields of an unpacked array of structs.
    thread_data_in_t fifo_wdata;

    always_comb begin
      fifo_wdata.addr = delay_out.addr;
      fifo_wdata.tex_id = delay_out.tex_id;
      fifo_wdata.texture_mode_u = delay_out.texture_mode_u;
      fifo_wdata.texture_mode_v = delay_out.texture_mode_v;
      fifo_wdata.texture_function = delay_out.texture_function;
      fifo_wdata.sfactor_op = delay_out.sfactor_op;
      fifo_wdata.dfactor_op = delay_out.dfactor_op;
      fifo_wdata.depth_func = delay_out.depth_func;
      fifo_wdata.inv_area = delay_out.inv_area;
      fifo_wdata.e0 = results[lane][0];
      fifo_wdata.e1 = results[lane][1];
      fifo_wdata.e2 = results[lane][2];
      fifo_wdata.v0_u = delay_out.v0_u;
      fifo_wdata.v0_v = delay_out.v0_v;
      fifo_wdata.v1_u = delay_out.v1_u;
      fifo_wdata.v1_v = delay_out.v1_v;
      fifo_wdata.v2_u = delay_out.v2_u;
      fifo_wdata.v2_v = delay_out.v2_v;
      fifo_wdata.v0_w = delay_out.v0_w;
      fifo_wdata.v0_z = delay_out.v0_z;
      fifo_wdata.v1_w = delay_out.v1_w;
      fifo_wdata.v1_z = delay_out.v1_z;
      fifo_wdata.v2_w = delay_out.v2_w;
      fifo_wdata.v2_z = delay_out.v2_z;
      fifo_wdata.v0_color = delay_out.v0_color;
      fifo_wdata.v1_color = delay_out.v1_color;
      fifo_wdata.v2_color = delay_out.v2_color;
    end

    sync_fifo #(
        .DATA_WIDTH($bits(thread_data_in_t)),
        .FIFO_DEPTH(ThreadFifoDepth)
    ) u_fifo (
        .clk(clk),
        .rst_n(rst_n),
        .data_i(fifo_wdata),
        .wr_en(out_fire),
        .rd_en(ready_in[lane]),
        .data_o(rdata),
        .fill_cnt(thread_fill[lane]),
        .fifo_full(),
        .fifo_almost_full(fifo_almost_full[lane]),
        .fifo_empty(fifo_empty)
    );

    assign valid_out[lane] = !fifo_empty;
    assign out_data[lane]  = thread_data_in_t'(rdata);
  end

  //
  // Status
  //

  // Registered, so it trails the state by one cycle. busy needs no term: it implies a head
  // triangle still in the input FIFO. A triangle still crossing from in_clk is not visible yet.
  // The thread FIFOs use fill_cnt, not fifo_empty: a group written into a FIFO takes cycles to reach
  // data_o, and fifo_empty would report that gap as empty.
  always_ff @(posedge clk) begin
    if (!rst_n) empty <= 1'b1;
    else
      empty <= in_empty && head_ready && !triangle_valid && !(|valid_pipe) && (thread_fill == '0);
  end

endmodule
