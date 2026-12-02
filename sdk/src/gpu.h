// Bare-metal driver for the GPU's control port (Zynq UltraScale+, standalone BSP).
//
// A frame is rendered one 128 x 128 tile at a time: clear the z-buffers, point the frontend at the
// tile and its box, let the visibility DMA stream the tile's triangles into the core, wait until the
// core is idle, then let the tile DMA write the tile's frame buffer to memory. The tile DMA leaves
// the clear color behind in the frame buffer as it reads it, so only the first tile needs a clear
// (its CLEAR, at the start of the frame).
//
// Who runs the tiles (gpu_set_mode):
//   GPU_MODE_CPU  this driver, tile by tile. The DMAs are polled, or with use_interrupts their
//                 interrupts are waited for (gpu_vis_dma_isr and gpu_tile_dma_isr, connected by the
//                 application). The core's idle state is always polled.
//   GPU_MODE_CP   the command processor: the driver writes the DMAs' frame registers and the frame
//                 size, starts it, and waits for the tile DMA's frame_done (its interrupt, the only
//                 one besides errors in this mode) or polls the command processor's BUSY.
// The frame buffers' clear (and, by the command processor, the z-buffers') is set up once: a frame
// that finished leaves them clear for the next, in the same mode with the same clear color.
#pragma once

#include <stdint.h>

#include "gpu_triangle.h"

#ifdef __cplusplus
extern "C"
{
#endif

// The DMAs' interrupts.
typedef enum
{
    GPU_IRQ_VIS_DMA,
    GPU_IRQ_TILE_DMA,
    GPU_IRQS
} gpu_irq_t;

typedef enum
{
    GPU_MODE_CPU, // reset
    GPU_MODE_CP,
} gpu_mode_t;

typedef struct
{
    uintptr_t base;     // the control port (GPU_CTRL_BASEADDR, gpu_map.h)
    int use_interrupts; // wait for the DMAs' interrupts instead of polling them
    gpu_mode_t mode;    // gpu_set_mode
    // The last frame finished in this mode: the frame buffers hold ready_color (each write-back leaves
    // CLEAR_VALUE behind), and after a command processor frame the z-buffers are clear too.
    int ready;
    uint32_t ready_color;
    // Kept by the interrupt handlers, per gpu_irq_t:
    volatile uint32_t irq_count[GPU_IRQS];    // interrupts handled
    volatile uint32_t irq_events[GPU_IRQS];   // the last one's events (GPU_INT_DONE, GPU_INT_ERROR)
    volatile uint32_t irq_spurious[GPU_IRQS]; // taken with no event pending
} gpu_t;

typedef enum
{
    GPU_OK = 0,
    GPU_TIMEOUT = -1,
    GPU_VIS_DMA_ERROR = -2,  // AXI or DataMover error during a tile
    GPU_TILE_DMA_ERROR = -3, // tile write-back got a bad write response
    GPU_BUS_ERROR = -4,      // a command processor register access got an error response
    GPU_BAD_SIZE = -5,       // width or height 0, or more than 256 tiles
    GPU_BAD_ALIGN = -6,      // gpu_frame_t's memory or stride not aligned as it says
    GPU_BAD_ADDRESS = -7,    // gpu_frame_t's memory past the DMAs' reach (4 GiB)
    GPU_COPY_ERROR = -8,     // the triangles' copy to PL DDR failed
} gpu_status_t;

// A frame's alignment: the tile DMA ignores BASE's bits 16..0 (AxiTileDma.scala, the tile's origin)
#define GPU_FRAME_ALIGN (128u << 10)

// A frame's visibility: a bit per triangle per tile, in 4 KiB chunks, every tile's first chunk
// first. Triangle i's bit in tile t is bit i % GPU_VISIBILITY_CHUNK of the bitmap's 4 KiB page
// i / GPU_VISIBILITY_CHUNK * tiles + t.
#define GPU_VISIBILITY_CHUNK 32768u // triangles
#define GPU_VISIBILITY_PAGE_SHIFT 12

// What a frame is drawn from, and where it goes, in memory the GPU's masters reach (PS DDR below
// 4 GiB). They do not see the CPU's caches: gpu_frame flushes the triangles and their visibility
// from them, and the frame must be memory the CPU does not cache (Xil_SetTlbAttributes
// NORM_NONCACHE on its 2 MiB blocks), or kept out of its caches by the caller. With PL DDR
// (GPU_PL_DDR), gpu_frame copies the triangles there, to the same address, by the GDMA.
typedef struct
{
    const gpu_triangle_t *triangles; // GPU_TRIANGLE_BYTES each, 32-byte aligned
    const uint64_t *visibility;      // the bitmap, GPU_VISIBILITY_CHUNK's; 4 KiB aligned
    uint32_t triangle_count;
    uint32_t *frame;        // ARGB, GPU_FRAME_ALIGN aligned, rows to the end of the last row of tiles
    uint32_t stride;        // bytes per frame row, a multiple of 512
    uint32_t width, height; // pixels; at most 256 tiles, tile t (t % tiles across, t / tiles across)
    uint32_t clear_color;   // ARGB, where no triangle draws
    // The triangles and visibility as the last frame sent them: not flushed or copied again
    int triangles_unchanged;
    // Four samples a pixel, averaged at the write-back: tiles of half the pixels a side
    int antialias;
} gpu_frame_t;

// The visibility bitmap's bytes for this many triangles.
static inline size_t gpu_visibility_bytes(uint32_t triangles, uint32_t tiles)
{
    return (((size_t)triangles + GPU_VISIBILITY_CHUNK - 1) / GPU_VISIBILITY_CHUNK * tiles) << GPU_VISIBILITY_PAGE_SHIFT;
}

// Whether triangle i touches a tile, the frame having tiles of them.
static inline int gpu_frame_visible(const gpu_frame_t *frame, uint32_t tiles, uint32_t tile, uint32_t i)
{
    const size_t page = (size_t)(i / GPU_VISIBILITY_CHUNK) * tiles + tile;
    const uint32_t bit = i % GPU_VISIBILITY_CHUNK;
    return (frame->visibility[(page << (GPU_VISIBILITY_PAGE_SHIFT - 3)) + bit / 64] >> (bit % 64)) & 1;
}

// Tiles across and down a frame.
uint32_t gpu_tile_size(const gpu_frame_t *frame); // pixels a side
uint32_t gpu_tiles_x(const gpu_frame_t *frame);
uint32_t gpu_tiles_y(const gpu_frame_t *frame);

void gpu_init(gpu_t *gpu, uintptr_t base);
uint32_t gpu_read(const gpu_t *gpu, uint32_t offset);
void gpu_write(const gpu_t *gpu, uint32_t offset, uint32_t value);

// The command processor's MODE, and the DMAs' interrupt masks for it: in GPU_MODE_CP only the tile
// DMA's frame_done and both DMAs' errors interrupt. Not while a frame is being rendered.
void gpu_set_mode(gpu_t *gpu, gpu_mode_t mode);

// The command processor back to its reset state (MODE kept), e.g. after a frame that never ended.
// The units are not reset.
void gpu_cp_soft_reset(const gpu_t *gpu);

// The command processor's clock cycles for its last frame (FRAME_CYCLES).
uint32_t gpu_cp_frame_cycles(const gpu_t *gpu);

// The tile DMA's clock cycles (mem_clk) for its last tile write-back (PERF).
uint32_t gpu_tile_dma_cycles(const gpu_t *gpu);

// The visibility DMA's stall counters: mem_clk cycles summed over tiles and frames since
// gpu_vis_dma_counters_clear (they wrap: 14 s at 300 MHz). Exact once the GPU is not rendering.
typedef struct
{
    uint32_t busy;             // working on a tile
    uint32_t vb_wait;          // scanning, no visibility coming in
    uint32_t cmd_wait;         // a command, the DataMover's queue full
    uint32_t retire_wait;      // all commands out, their triangles still on their way
    uint32_t tri_starved;      // triangles in flight, no beat from the DataMover
    uint32_t tri_backpressure; // a triangle the core does not take
    uint32_t commands;         // DataMover commands issued, not cycles
} gpu_vis_dma_counters_t;

void gpu_vis_dma_counters(const gpu_t *gpu, gpu_vis_dma_counters_t *counters);
void gpu_vis_dma_counters_clear(const gpu_t *gpu);

// Interrupt handlers, for the interrupt controller to call with the gpu_t (XScuGic_Connect): each
// takes its DMA's pending events, clears them, which drops the line, and counts the interrupt.
void gpu_vis_dma_isr(void *gpu);
void gpu_tile_dma_isr(void *gpu);

// Frontend, orchestrator, input FIFO and all four threads report idle, twice in a row.
gpu_status_t gpu_wait_idle(const gpu_t *gpu);

// The frame buffers filled with color (the tile DMA's CLEAR), and color left behind by every
// write-back from then on. The core must be idle.
gpu_status_t gpu_clear_frame_buffers(const gpu_t *gpu, uint32_t color);

// Texture id (a triangle's tex_id): 1 << log2_size texels square, ARGB, in Morton order (bit 2i of
// a texel's index is bit i of its x, bit 2i + 1 bit i of its y: gpu_texel_index), at a multiple of
// their own size in bytes, inside the texture window (gpu_map.h). Waits until the GPU is not
// rendering a frame, then flushes the texels from the data cache (with PL DDR, copies them there,
// to the same address) and the texture caches (gpu_flush_texture_caches). Returns 0, or -1 if the
// GPU cannot use them where they are or does not stop rendering.
int gpu_set_texture(const gpu_t *gpu, uint32_t id, const uint32_t *texels, uint32_t log2_size);
uint32_t gpu_texel_index(uint32_t x, uint32_t y);
// Every thread's texture cache flushed (THREAD_REG_CACHE's CACHE_FLUSH), and the L2 if there is one,
// so that they hold no texels from before, once no frame is on its way: the command processor and
// both DMAs not busy, the core idle (gpu_wait_idle). The flush resets the cache, which would break
// a line fill under way. GPU_TIMEOUT if the GPU stays busy.
gpu_status_t gpu_flush_texture_caches(const gpu_t *gpu);

// One tile, each step on its own (GPU_MODE_CPU), any tile in any order; GPU_BAD_ALIGN and
// GPU_BAD_ADDRESS as gpu_frame.
gpu_status_t gpu_clear_zbuffers(const gpu_t *gpu); // every thread's back to 1.0, the far plane
// The frontend's tile box: from the tile's first pixel to its last, or the frame's when the tile
// runs past it.
void gpu_set_tile(const gpu_t *gpu, const gpu_frame_t *frame, uint32_t tile_x, uint32_t tile_y);
gpu_status_t gpu_stream_tile(const gpu_t *gpu, const gpu_frame_t *frame, uint32_t tile);
gpu_status_t gpu_write_back_tile(const gpu_t *gpu, const gpu_frame_t *frame, uint32_t tile);

// The whole frame, by the tiles' runner of gpu->mode. On failure *failed_tile says where it stopped;
// GPU_BAD_SIZE, GPU_BAD_ALIGN or GPU_BAD_ADDRESS, for a frame outside gpu_frame_t's limits, before
// anything.
gpu_status_t gpu_frame(gpu_t *gpu, const gpu_frame_t *frame, uint32_t *failed_tile);

const char *gpu_status_name(gpu_status_t status);

#ifdef __cplusplus
}
#endif
