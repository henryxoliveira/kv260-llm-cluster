# Architecture

> Living document. Describes what exists today and, clearly marked, what's planned.

## What exists today

Nothing here has run on a board yet. The engine is verified in simulation and has been
through synthesis, placement and routing on its own.

- **`hw/rtl/matvec_int8.sv`**: the v1 int8 matvec engine. 16 int8 multiplies per clock,
  one int32 result per group, no stalls between rows or groups. Verified bit-exact
  against NumPy in simulation. Not yet wrapped in AXI.
- **`hw/rtl/sdp_ram.sv`**: a small simple-dual-port block RAM that holds `x`. It is a
  separate module so synthesis keeps it as block RAM (see "What Vivado built").
- **`hw/tb/`**: `gen_vectors.py` (the NumPy golden model), `tb_matvec_int8.sv`,
  `tb_sdp_ram.sv`, and a Makefile with `make`, `make lint`, `make trace`, `make clean`.
- **`hw/scripts/synth_ooc.tcl`**: out-of-context Vivado build of the engine with
  utilization, timing and DRC reports.
- **`runtime/src/matvec.c`**: CPU fp32 matvec, plus an int8 matvec that sums per row.
  It uses the engine's integer arithmetic but not its per-group output shape.
- **`runtime/net/`**: TCP helpers (send_all/recv_all, TCP_NODELAY), not used yet.

Step-by-step notes on how this was built are in [`journal/`](journal/).

## The group-sum contract

llama2.c's quantized matmul (`runq.c`) does not compute one integer per row. It sums each
group of `GS` elements in int32, scales that sum by two floats, and adds up the floats:

```c
for (j = 0; j <= n - GS; j += GS) {
    for (k = 0; k < GS; k++) ival += x->q[j+k] * w->q[in+j+k];
    val += (float)ival * w->s[(in+j)/GS] * x->s[j/GS];
    ival = 0;
}
```

So the engine's job is the inner loop only. For a `d × n` matrix it emits
`d × (n / GS)` int32 values, in the order row 0 group 0, row 0 group 1, and so on:

```
y[row][group] = sum over the GS elements of the group of  W[row][k] * x[k]
```

`y_last` is high on the final value of the whole matvec.

Group size is a runtime setting, not a build setting. `GS` is 64 by default, and
llama2.c's `export.py` halves it until it divides `dim`. The engine is told lengths in
**beats** (one beat = `LANES` = 16 int8):

| Model | `dim` | `GS` | `cfg_row_beats` = n / 16 | `cfg_group_beats` = GS / 16 | Results per row |
|---|---|---|---|---|---|
| stories15M | 288 | 32 | 18 | 2 | 9 |
| stories110M | 768 | 64 | 48 | 4 | 12 |
| TinyLlama-1.1B | 2048 | 64 | 128 | 4 | 32 |

The table shows matrices whose input width is `dim`. Setting
`cfg_group_beats = cfg_row_beats` gives one result per row.

### Interface in one paragraph

Hold `cfg_row_beats`, `cfg_group_beats` and `cfg_rows` steady for the whole job. Write
`x` into the engine's RAM through `x_wr_*` before streaming, and never during a run.
Stream `W` row-major on `w_valid` / `w_ready` / `w_data`, with element `k` of a beat in
bits `[8k+7:8k]`. Take results on `y_valid` / `y_ready` / `y_data` / `y_last`.

## Why the float scales stay on the ARM

1. **Exactness.** Everything in the fabric is integer math, so simulation can demand a
   bit-for-bit match with NumPy. There is no rounding to argue about.
2. **Same answer as `runq.c`.** Float addition depends on the order of operations. The
   ARM applies the scales and adds the groups in the same order as `runq.c`. A group sum
   is at most 2^20 for `GS = 64`, far below 2^24, so converting it to float32 loses
   nothing.
3. **Cost.** Float multipliers and adders in fabric are much larger than int8 ones, and
   doing it right needs its own verification effort.

The price is output volume: one int32 per group instead of one float per row. That is
4 bytes out for every `GS` bytes of weights in, which works out to 12.5% at `GS = 32` and
6.25% at `GS = 64`. This is arithmetic, not a measurement. Moving the scales into fabric
is a later optimization, and this ratio is what it would buy back.

## Pipeline

One beat per clock. Stage numbers are for `LANES = 16`; the adder tree depth follows
`LANES`.

| Stage | Work | Built from |
|---|---|---|
| S0 | Handshake. Three counters: beat-in-row (the `x` address), beat-in-group, row | fabric logic |
| S1 | Synchronous `x` RAM read; weight beat registered beside it | RAMB36, DSP A register |
| S2 | Operand registers | DSP A and B registers |
| S3 | 16 signed 8×8 products | DSP M register |
| S4 | Product register | DSP P register |
| S5–S8 | Adder tree, one register per level: 16→8→4→2→1 | fabric adders |
| S9 | Accumulator. The first beat of a group loads it, later beats add | fabric adder |
| S10 | Output FIFO of `{last, data}`, 16 entries | LUT RAM |

Three properties hold the design together:

- **The pipeline never stalls in the middle.** Every data register captures on every
  clock. A 1-bit `valid` travels beside the data and says whether it means anything.
- **Backpressure uses credits.** A register counts results that are promised but not yet
  taken. It goes up when the last beat of a group is accepted and down when a result
  leaves. `w_ready` is simply `outstanding < FIFO_DEPTH`. Every group already inside the
  pipeline has a FIFO slot reserved, so nothing inside ever needs to wait, and `w_ready`
  depends on one register only.
- **Load on first beat.** The accumulator never spends a cycle being cleared, so groups
  and rows run back to back.

Latency is 10 clocks from the last beat of a group to its result being offered, measured
in simulation (see below). Reset is synchronous, active low, and only on control state.
Data registers have no reset, which is what lets the multiplier registers live inside the
DSP slices.

### Bit widths

| Signal | Bits | Worst case |
|---|---|---|
| one product | 16 signed | −128 × −128 = 2^14 |
| one beat of 16 | 20 signed | 2^18 |
| one 64-element group | int32 | 2^20 |
| one 8,192-column row | int32 | 2^27 |

The widest supported row is `LANES × MAX_COL_WORDS` = 8,192 columns. A build-time check
rejects parameters that could overflow int32.

## Verified in simulation

Verilator 5.054 on a Mac, vectors from NumPy 2.5.5 at seed 1. **Simulation results, not
board results.**

- 59,999 int32 outputs matched at `LANES = 16` and 101,024 at `LANES = 8`, with zero
  mismatches, across real model shapes, extreme values, identity, edge shapes, 48 random
  shapes and mid-job resets, each under a 3×3 cross of input and output stall rates.
- With no stalls, every job took exactly `beats + 10` cycles and `w_ready` was never
  low. For the stories15M shape (`n = 288`, `GS = 32`, 576 beats) that is 586 cycles,
  98.3% utilization.
- Four deliberate RTL bugs were each caught by the suite.

Details: [`journal/03-verification.md`](journal/03-verification.md) and
[`journal/04-deliberate-bugs.md`](journal/04-deliberate-bugs.md).

## What Vivado built

Vivado 2025.2, part `xck26-sfvc784-2LV-c`, out-of-context, 5.000 ns clock (200 MHz),
through placement and routing. **Not a board result**, and not a full-design result.

| Resource | Used | Of |
|---|---|---|
| CLB LUTs | 371 | 117,120 |
| CLB registers | 362 | 234,240 |
| RAMB36 | 2 | 144 |
| DSP48E2 | 16 | 1,248 |

| Timing | |
|---|---|
| Worst setup slack (WNS) | +2.317 ns |
| Worst hold slack (WHS) | +0.041 ns |
| Worst path | block RAM output → DSP B input register, no logic in between |

Each DSP reports `AREG=2 BREG=1 MREG=1 PREG=1`, so the operand, multiply and product
registers are all inside the slice, and Vivado raised no DSP pipelining DRC warnings.

Two things the RTL does specifically to get this mapping:

- **`use_dsp` on the multiplier.** Left alone, Vivado built each 8×8 multiply from LUTs
  (0 DSPs).
- **`x` RAM in its own module behind `keep_hierarchy`.** Once the DSPs existed, one
  absorbed the RAM's read register and the RAM fell back to about 1,200 LUTs.

What this number does **not** cover:

- Paths through the ports (`cfg_*`, `w_valid`, `y_ready`, ...) are untimed, because
  nothing is on the other side of them yet. WNS is register-to-register inside the
  engine only.
- Clock skew is not modeled out of context (Vivado warning `Timing 38-242`).
- It says nothing about a full design with the Zynq PS, DMA and interconnect around it.

Details: [`journal/05-synthesis.md`](journal/05-synthesis.md).

## Planned

### Matvec engine (PL)

```
 DDR ──AXI DMA──► weight stream ──► LANES × DSP MAC ──► adder tree ──► accumulator ──► y (int32 per group)
                                          ▲
                       x in block RAM (loaded once per matvec)
```

- AXI4-Stream wrapper around the engine, fed by AXI DMA, plus AXI-Lite control registers
- Load it on the board and run stories15M through it
- Weights laid out in DDR so DMA reads are long contiguous bursts
- Later: float scales in fabric, larger activation buffers in UltraRAM

### Runtime (PS)

- Starts from llama2.c: model loading, tokenizer, attention, softmax, sampling on the A53 cores
- `matmul()` dispatches to the CPU or FPGA backend
- Applies the per-group float scales to the engine's int32 group sums

### Multi-board

- Pipeline parallelism (split by layers), then tensor parallelism (split every matrix)
- Plain TCP sockets on the ARM side
