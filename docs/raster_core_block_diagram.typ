#import "@preview/fletcher:0.5.8" as fletcher: diagram, edge, node
#import "@preview/splash:0.5.0": tol-light


// #import "@preview/meshpad:0.1.2": grid-paper
// #let back = grid-paper(size: (100, 100), kind: "dot", step: 0.5, major-every: 2)
// #set page(background: back)

#set page(width: auto, height: auto, margin: 10mm, fill: white)
#set text(font: "DejaVu Sans Mono", size: 9pt, fill: black)

// Color palette

#let colors = (
  forest: tol-light.light-blue,
  yellow: tol-light.light-yellow,
  green: tol-light.mint,
  purple: tol-light.pink,
  blue: tol-light.light-cyan.darken(15%),
  red: tol-light.orange,
  orange: tol-light.pear,
  gray: tol-light.pale-grey,
)



#align(center)[
  #text([Lviv GPU Block Diagram], size: 4em, weight: "bold", spacing: 0.5em)
  #v(-2em)

  #line(length: 600pt, stroke: 3pt + black)
]

#v(5em)

// By an AXI link's line: the read and write transactions it can have outstanding
#let outstanding(from, to, rd, wr, note: none, side: right) = edge(
  from,
  to,
  stroke: none,
  label: [#rd, #wr#if note != none [ #note]],
  label-side: side,
  label-sep: 6pt,
  label-fill: white,
)

#diagram(
  node-stroke: 1pt + black,
  node-corner-radius: 0pt,
  edge-corner-radius: 0pt,
  edge-stroke: 1.6pt + black,
  mark-scale: 60%,
  spacing: (40pt, 30pt),

  //

  //
  // Triagle DMA
  //
  node(
    (-1, 2),
    fill: colors.forest,
    width: 110pt,
    height: 60pt,
    name: <vis_dma>,
    [
      #align(center)[
        #text(size: 12pt, weight: "bold")[Visibility DMA]

      ]
    ],
  ),
  edge(
    <vis_dma>,
    <tri_dma>,
    "->",
    label: [#text("Datamover Command Stream", weight: 700)],
    label-side: center,
    label-size: 8pt,
  ),
  node((-2.5,2), [#text("PS DDR", weight: "bold", 14pt)], name: <DDR_VIS_DMA>, stroke: 0pt),
  edge(<DDR_VIS_DMA>, <vis_dma>, "->", label: "/128b", label-side: center),
  outstanding(<DDR_VIS_DMA>, <vis_dma>, 8, 0),

  //
  // Triagle DMA
  //
  node(
    (-1, 1),
    fill: colors.forest,
    width: 110pt,
    height: 60pt,
    name: <tri_dma>,
    [
      #align(center)[
        #text(size: 12pt, weight: "bold")[Triangle DMA]

      ]
    ],
  ),
  node((-2.5,1), [#text("PL DDR", weight: "bold", 14pt)], name: <DDR_TRI_DMA>, stroke: 0pt),
  edge(<DDR_TRI_DMA>, <tri_dma>, "->", label: "/512b", label-side: center),
  outstanding(<DDR_TRI_DMA>, <tri_dma>, 32, 0),

  //
  // Control Unit
  //
  node(
    (-1, 3),
    fill: colors.red,
    width: 110pt,
    height: 100pt,
    name: <cu>,
    [
      #align(center)[
        #text(size: 12pt, weight: "bold")[Control Unit]

      ]
    ],
  ),

  node(
    (0, 3.5),
    fill: colors.gray,
    width: 35pt,
    height: 60pt,
    inset: -1pt,
    name: <per_intercon>,
    [
      #align(center)[
        #text(size: 10pt, weight: "bold")[Ctrl X-Bar]

      ]
    ],
  ),

  let cu_stroke = stroke(paint: black.lighten(50%), dash: (2pt, 8pt)),

  edge(<cu>, (-0.4, 3), (-0.4, 3.35), (rel: (0, -0.15), to: <per_intercon.east>), "-|>", stroke: cu_stroke),
  outstanding(<cu.east>, (-0.33, 3), 0, 1, side: left),

  edge((0, 2), <vis_dma>, "-|>", stroke: cu_stroke),
  edge(
    <per_intercon>,
    (0, 1.10),
    (rel: (0, 0.1), to: <tri_fifo.west>),
    "-|>",
    shift: 0%,
    stroke: cu_stroke,
    corner: right,
  ),
  edge((0, 2), <front.west>, "-|>", stroke: cu_stroke),
  edge((0, 4.9), "d,d,d,l", <tile_dma>, "-|>", stroke: cu_stroke),

  edge(<per_intercon>, (0, 4.9), (0.2, 4.9), (rel: (-0.05, 0), to: <thread-0.north>), "-|>", stroke: cu_stroke),
  edge((0.2, 4.9), (0.7, 4.9), (rel: (-0.05, 0), to: <thread-1.north>), "-|>", stroke: cu_stroke),
  edge((0.7, 4.9), (1.2, 4.9), (rel: (-0.05, 0), to: <thread-2.north>), "-|>", stroke: cu_stroke),
  edge((1.2, 4.9), (1.7, 4.9), (rel: (-0.05, 0), to: <thread-3.north>), "-|>", stroke: cu_stroke),

  node((-2.5,4), [#text("CPU", weight: "bold", 14pt)], name: <cpu_ctrl>, stroke: 0pt),
  edge(<cpu_ctrl>, (-0.4, 4), (-0.4, 3.65), (rel: (0, 0.15), to: <per_intercon.east>), "-|>", stroke: cu_stroke),
  edge(<cpu_ctrl>, (-0.4, 4), stroke: none, label: "/32b", label-side: center),
  outstanding(<cpu_ctrl>, (-0.4, 4), 32, 32),

  //
  // Triagle Fifo
  //
  node(
    (1, 1),
    fill: colors.blue,
    inset: 20pt,
    // width: 250pt,
    name: <tri_fifo>,
    [
      #align(center)[
        #text(size: 12pt, weight: "bold")[Triangle FIFO]

      ]
    ],
  ),

  edge(<tri_dma>, <tri_fifo>, "->"),

  //
  // Thread Frontend
  //
  node(
    (1, 2),
    fill: colors.blue,
    inset: 30pt,
    width: 200pt,
    name: <front>,
    [
      #align(center)[
        #text(size: 12pt, weight: "bold")[Thread Frontend]

        // #v(6pt)
        // #text(size: 8.5pt)[
        //   Initial per Triangle Setup\
        //   and bounding box calculation
        // ]
      ]
    ],
  ),
  edge(<tri_fifo>, <front>),

  node(
    (1, 3.25),
    inset: 4pt,
    fill: colors.yellow,
    layer: 100000,
    name: <orch_fifo>,
    [#text(size: 12pt, weight: "bold")[Thread Fifos]],
  ),
  //
  // Thread Orchestrator
  //
  node(
    (1, 3),
    fill: colors.blue,
    inset: 0pt,
    width: 200pt,
    height: 80pt,
    name: <orch>,
    [
      #align(center)[
        #text(size: 12pt, weight: "bold")[Thread Orchestrator]

        // #v(6pt)
        // #text(size: 8.5pt)[
        //   Traverses the bounding box in a snake pattern\
        //   interpolating the per-pixel (per-thread) coefficients\
        //   and synchronizes the threads

        //   #v(4pt)
        //   Pixel rejection ($e_(0,1,2) >= 0$ and $Z$) is done on threads
        // ]
      ]
    ],
  ),

  edge(
    <front>,
    <orch>,
    "-|||->",
    label: " 300MHz\n 500MHz",
    label-side: left,
    label-size: 8pt,
    label-fill: rgb("0000"),
  ),

  //
  // Upper per-thread Data Bus
  //
  edge(<orch.south>, (1, 4.5), "-", label: [per-thread data], label-side: center),
  edge((0.25, 4.5), (1.75, 4.5), "-"),

  //
  // THREADS, EACH ENCLOSING ITS TEXTURE LUT COPY AND L1 CACHE
  //
  ..range(4)
    .map(i => {
      let x = 0.25 + i * 0.5
      let head-name = label("head-" + str(i))
      let lut-name = label("lut-" + str(i))
      let l1-name = label("l1-" + str(i))
      let thread-name = label("thread-" + str(i))

      (
        // 1. Internal Thread Title Node
        node(
          (x, 5.7),
          align(top, text(weight: 700, size: 10pt)[Thread~#i]),
          name: head-name,
          stroke: 0pt,
          inset: 5pt,
          width: 40pt,
          height: 32pt,
          fill: none,
        ),

        // 2. Texture LUT copy: one per thread, all written together
        node(
          (x, 6.1),
          [#text(weight: "bold", size: 7pt)[Texture\ LUT]],
          fill: colors.orange,
          inset: 0pt,
          width: 34pt,
          height: 22pt,
          name: lut-name,
        ),

        // 3. Internal L1 Cache Node (Now an explicit node)
        node(
          (x, 7),
          [#text(weight: "bold", size: 8.5pt)[L1\ Cache]],
          fill: colors.yellow,
          width: 36pt,
          height: 36pt,
          name: l1-name,
        ),

        // 4. Green Outer Container Enclosing Title + Texture LUT + L1 Cache
        node(
          enclose: (head-name, lut-name, l1-name),
          fill: colors.green,
          inset: 8pt,
          name: thread-name,
        ),

        // Top bus dropping into the Thread Container
        edge((x, 4.5), label("thread-" + str(i) + ".north"), "->"),

        // Direct connection from BOTTOM of L1 Cache out to the L2 Bus
        edge(l1-name, (x, 6.5), "<|-", stroke: 0.75pt, mark-scale: 120%),
      )
    })
    .flatten(),

  //
  // L2 Cache
  //
  node(
    (-1, 6.5),
    fill: colors.yellow,
    height: 80pt,
    width: 60pt,
    name: <l2>,
    [
      #align(center)[
        #text(size: 12pt, weight: "bold")[L2\ Cache]
      ]
    ],
  ),

  // Shared L2 Bus Line connecting L2 Cache directly to each L1 Cache
  edge(<l2.east>, (1.75, 6.5), "-", stroke: 0.75pt, snap-to: (auto, none)),
  edge(<l2.east>, (0.09, 6.5), stroke: none, label: "/128b", label-side: center),
  outstanding(<l2.east>, (0.09, 6.5), 1, 0, note: "each"),

  // DDR to L2
  node((-2.5,6.5), [#text("PL DDR", weight: "bold", 14pt)], name: <DDR_L2>, stroke: 0pt),
  edge(<DDR_L2>, <l2>, "->", label: "/512b", label-side: center),
  outstanding(<DDR_L2>, <l2>, 8, 0),

  //
  // Tile Frame-buffer
  //
  node(
    (0.5, 9),
    fill: colors.purple,
    height: 120pt,
    width: 120pt,
    name: <tile_buffer>,
    [
      #align(center)[
        #text(size: 12pt, weight: "bold")[Tile Frame Buffer]
      ]
    ],
  ),

  //
  // Tile Z-buffer
  //
  node(
    (1.5, 9),
    fill: colors.purple,
    height: 120pt,
    width: 120pt,
    name: <z_buffer>,
    [
      #align(center)[
        #text(size: 12pt, weight: "bold")[Tile Z-Buffer]
      ]
    ],
  ),

  // ORDER MATTERS - don't fix it if ain't broken
  edge(<tile_buffer.north>, (0.5, 8.1), "<-"),
  edge((0.5, 8.1), (0.2, 8.1), "-"),
  edge((0.2, 8.121), (rel: (-0.05, 0), to: <thread-0.south>), "*->"),
  edge((0.489, 8.1), (0.7, 8.1), (rel: (-0.05, 0), to: <thread-1.south>), "*->"),
  edge((0.689, 8.1), (1.2, 8.1), (rel: (-0.05, 0), to: <thread-2.south>), "*->"),
  edge((1.7, 8.12), (rel: (-0.05, 0), to: <thread-3.south>), "*->"),

  edge((0.3, 7.9), (1.8, 7.9), "-", crossing: true),
  edge((1.5, 7.865), <z_buffer.north>, "*->"),
  edge((1.5, 7.865), (1.5, 8.2), "*-"),
  edge((0.3, 7.935), (rel: (0.05, 0), to: <thread-0.south>), "*->"),
  edge((0.8, 7.935), (rel: (0.05, 0), to: <thread-1.south>), "*->"),
  edge((1.3, 7.935), (rel: (0.05, 0), to: <thread-2.south>), "*->"),
  edge((1.8, 7.935), (rel: (0.05, 0), to: <thread-3.south>), "*->"),

  edge((1.4, 8.1), (1.6, 8.1), "-", crossing: true),
  edge((1.189, 8.1), (1.7, 8.1), "*-"),

  //
  // Tile DMA
  //
  node(
    (-1, 9),
    fill: colors.forest,
    height: 80pt,
    width: 60pt,
    name: <tile_dma>,
    [
      #align(center)[
        #text(size: 12pt, weight: "bold")[2D\ DMA]
      ]
    ],
  ),

  // DDR to 2D DMA
  node((-2.5,9), [#text("PS DDR", weight: "bold", 14pt)], name: <DDR_2D_DMA>, stroke: 0pt),
  edge(<DDR_2D_DMA>, <tile_dma>, "<-", label: "/128b", label-side: center),
  outstanding(<DDR_2D_DMA>, <tile_dma>, 0, 8),
  // 2D DMA to Frame Buffer
  edge(<tile_dma>, <tile_buffer>, "<-|||->", text("300MHz  500MHz")),
)

#v(2em)

// Legend
#box(stroke: 0.5pt + black, fill: white, inset: 8pt, grid(
  columns: 2,
  column-gutter: 12pt,
  align: horizon,
  diagram(
    edge-stroke: 1.6pt + black,
    mark-scale: 60%,
    spacing: 40pt,
    edge((0, 0), (1.5, 0), "->", label: "/128b", label-side: center),
    outstanding((0, 0), (1.5, 0), 8, 12),
  ),
  [AXI link, 128-bit data:\ up to 8 read and 12 write transactions outstanding],
))
