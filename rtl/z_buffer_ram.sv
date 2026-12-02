// Z buffer of a thread: four banks, one for each value of the address's two low bits, each a block
// RAM of its own. A write goes to one bank; the scrub (after reset) writes all four, so it clears
// four entries a clock.
//
// Latency: a write lands 2 cycles after wr_en; read data appears 1 + PIPELINE_REGISTERS cycles after
// rd_en (the bank's array read, its output register, then the bank select's registers).
module z_buffer_ram #(
    parameter int          ADDR_WIDTH         = 12,
    parameter int          PIPELINE_REGISTERS = 2,  // at least 1
    parameter logic [31:0] RESET_Z_VALUE      = 32'h3F80_0000
) (
    input  logic clk,
    input  logic rst_n,
    output logic ready,

    // Port A: Write port
    input logic                  wr_en,
    input logic [ADDR_WIDTH-1:0] wr_addr,
    input logic [          31:0] din,

    // Port B: Read port
    input  logic                  rd_en,
    input  logic [ADDR_WIDTH-1:0] rd_addr,
    output logic [          31:0] dout
);

  localparam int Banks = 4;
  localparam int BankAw = ADDR_WIDTH - 2;
  localparam int BankDepth = 1 << BankAw;
  localparam int SelectRegs = PIPELINE_REGISTERS - 1;  // after the bank select

  // =========================================================================
  // Reset / Scrubbing Logic
  // =========================================================================
  typedef enum logic [1:0] {
    ZBUF_SCRUB,
    ZBUF_DRAIN,
    ZBUF_READY
  } zbuf_state_t;

  zbuf_state_t              zbuf_state;
  logic        [BankAw-1:0] scrub_addr;
  logic        [ Banks-1:0] ram_wr_en;
  logic        [BankAw-1:0] ram_wr_addr;
  logic        [      31:0] ram_din;

  // While scrubbing, clear all memory locations to RESET_Z_VALUE.
  assign ready = (zbuf_state == ZBUF_READY);

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      ram_wr_en   <= '0;
      ram_wr_addr <= '0;
      ram_din     <= '0;
    end else begin
      for (int b = 0; b < Banks; b++)
        ram_wr_en[b] <= (zbuf_state == ZBUF_SCRUB) || (wr_en && ready && wr_addr[1:0] == 2'(b));
      ram_wr_addr <= (zbuf_state == ZBUF_SCRUB) ? scrub_addr : wr_addr[ADDR_WIDTH-1:2];
      ram_din     <= (zbuf_state == ZBUF_SCRUB) ? RESET_Z_VALUE : din;
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      zbuf_state <= ZBUF_SCRUB;
      scrub_addr <= '0;
    end else begin
      case (zbuf_state)
        ZBUF_SCRUB: begin
          if (scrub_addr == BankAw'(BankDepth - 1)) begin
            zbuf_state <= ZBUF_DRAIN;
          end else begin
            scrub_addr <= scrub_addr + 1'b1;
          end
        end
        ZBUF_DRAIN: begin
          zbuf_state <= ZBUF_READY;
        end
        ZBUF_READY: begin
          // Stay ready until reset.
        end
        default: begin
        end
      endcase
    end
  end

  // =========================================================================
  // Block RAM Storage: a bank's array read and its output register
  // =========================================================================
  logic [31:0] bank_dout[Banks];

  for (genvar b = 0; b < Banks; b++) begin : g_bank
    (* ram_style = "block", cascade_height = 1 *)
    logic [31:0] mem[BankDepth];
    logic [31:0] core_data, dout_reg;

    always_ff @(posedge clk) begin
      if (ram_wr_en[b]) mem[ram_wr_addr] <= ram_din;
    end

    always_ff @(posedge clk) begin
      if (rd_en) begin
        core_data <= mem[rd_addr[ADDR_WIDTH-1:2]];
        dout_reg  <= core_data;
      end
    end

    assign bank_dout[b] = dout_reg;
  end

  // =========================================================================
  // Bank select, then its registers
  // =========================================================================
  logic [1:0] sel_core, sel_dout;
  always_ff @(posedge clk) begin
    if (rd_en) begin
      sel_core <= rd_addr[1:0];
      sel_dout <= sel_core;
    end
  end

  logic [31:0] selected;
  assign selected = bank_dout[sel_dout];

  if (SelectRegs > 0) begin : g_select_regs
    logic [31:0] select_pipe[SelectRegs];
    always_ff @(posedge clk) begin
      if (rd_en) begin
        select_pipe[0] <= selected;
        for (int i = 1; i < SelectRegs; i++) select_pipe[i] <= select_pipe[i-1];
      end
    end
    assign dout = select_pipe[SelectRegs-1];
  end else begin : g_no_select_regs
    assign dout = selected;
  end

endmodule
