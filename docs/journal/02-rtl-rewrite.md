# 02: RTL rewrite — pipelined group-sum engine

**Date:** 2026-12-24 · **Branch:** `matvec-v1` · **Commit:** `5128016`

## Goal of this step

Replace the starter `hw/rtl/matvec_int8.sv` with the engine that will go on the board:
16 int8 multiplies per clock, one int32 per **group**, and no stalls between rows or
groups.

## What changed at the interface

| Old | New | Why |
|---|---|---|
| `cfg_col_words` | `cfg_row_beats`, `cfg_group_beats`, `cfg_rows` | Group length and row count are now runtime settings |
| `act_wr_*` | `x_wr_*` | Renamed to match the math (`y = W·x`) |
| no end marker | `y_last` | Marks the final result of the whole matvec (a future AXI `TLAST`) |
| `ELEM_W`, `ACC_W` parameters | fixed at 8 and 32 | The engine is int8 in, int32 out by contract |
| `LANES = 8` | `LANES = 16` | One 128-bit AXI HP port delivers 16 bytes per clock |

Setting `cfg_group_beats = cfg_row_beats` gives the starter's old one-result-per-row
behavior.

## The pipeline

| Stage | Work | Becomes |
|---|---|---|
| S0 | Handshake; three counters: beat-in-row, beat-in-group, row | fabric logic |
| S1 | Synchronous x RAM read; weight beat registered beside it | block RAM |
| S2 | Operand registers | DSP48E2 A/B registers |
| S3 | 16 signed 8×8 products | DSP48E2 M register |
| S4 | Product register | DSP48E2 P register |
| S5–S8 | Adder tree, one register per level: 16→8→4→2→1 | fabric adders |
| S9 | Accumulator; first beat of a group loads it | fabric adder |
| S10 | Output FIFO of `{last, data}` | LUT RAM |

The "Becomes" column is the *intent* of the coding style. Whether Vivado really maps it
that way is checked in step 5.

## The three ideas worth understanding

**1. A pipeline that never stalls needs no enables.** Every data register captures on
every clock. A 1-bit `valid` travels beside the data in a shift register and says whether
the contents mean anything. Its length is derived from `LANES` (4 fixed stages plus
`$clog2(LANES)` tree levels), not written as a literal.

**2. Credits move flow control to the entrance.** A register `outstanding` counts results
that are promised but not yet taken: +1 when the last beat of a group is accepted, −1
when a result leaves on `y`. New beats are accepted only while
`outstanding < FIFO_DEPTH`. So every group already inside the pipeline has a FIFO slot
waiting for it, and no stage needs a "wait" signal. `w_ready` comes straight from that
one register and does not depend on `w_valid` or `y_ready`.

**3. Load on first beat.** The accumulator either starts fresh with this beat's sum or
adds to its running total. No cycle is spent clearing it, so group N+1 can follow group N
on the next clock. It also means the accumulator needs no reset.

## Why the starter could not do groups

It had one counter, `col_idx`, doing two jobs: addressing `x` and deciding when a result
is finished. Shorten it to one group and it re-reads the first group of `x` forever. The
rewrite has separate counters because those are separate questions:

- `beat_in_row` restarts at the end of each **row** (it is the `x` address).
- `beat_in_group` restarts at the end of each **group**.
- `row` detects the last row, to drive `y_last`.

## Bit widths

| Signal | Bits | Worst case |
|---|---|---|
| one product | 16 signed | −128 × −128 = +16,384 = 2^14 (15 signed bits stop at 16,383) |
| one beat, 16 lanes | 20 signed | 16 × 2^14 = 2^18 |
| one 64-element group | fits in 32 | 2^20 |
| one 8,192-column row | fits in 32 | 2^27 |

Each tree level adds one bit, because the sum of two N-bit numbers needs N+1 bits. A
group sum under 2^24 also converts to float32 exactly, which is what lets the ARM
reproduce `runq.c`. These are arithmetic facts, not measurements. The extreme test cases
in step 3 exercise them.

## Reset policy

Synchronous, active low, and only on control state: valid bits, counters, FIFO pointers.
Data registers have no reset. A DSP48E2's internal registers have no asynchronous reset,
so asking for one would push those registers out of the DSP and into fabric flip-flops.

## Checks built into the RTL

- **Elaboration-time parameter checks:** `LANES`, `MAX_COL_WORDS` and `FIFO_DEPTH` must
  be powers of two, and the widest row must not be able to overflow int32. Verified with
  Verilator 5.054: `-GLANES=12` and `-GMAX_COL_WORDS=8192` both stop the build.
- **Assertions** (simulation only, under `` `ifndef SYNTHESIS ``): `y` holds steady until
  taken; the FIFO never overflows or underflows; `outstanding` never exceeds
  `FIFO_DEPTH`; the FIFO never holds more than was promised; the config is in range.

## Lint result

`verilator --lint-only -Wall --assert` on the RTL alone, Verilator 5.054: **no warnings**
at `LANES` = 16, 8 and 4, and with `-DSYNTHESIS`. No waivers were needed in the RTL.

## Things I had to look up or think hard about

- **Part-selects are unsigned.** `word[8*lane +: 8]` is unsigned even if `word` is signed.
  Each element is copied into a `logic signed [7:0]` before the multiply. Step 4 breaks
  this on purpose to prove the tests notice.
- **Widening before arithmetic.** `PRODUCT_W'(a) * PRODUCT_W'(b)` sign-extends both
  operands to 16 bits first, so the multiply happens at full width.
- **Generate blocks can reference each other by name.** Level N of the adder tree reads
  `g_tree[N-1].sum_q[...]`. That lets each level have its own width.

## Concepts to be able to explain

- Pipelining and latency: more stages means a shorter critical path but more cycles
  before the first result. Throughput is unchanged at one beat per clock.
- Credit-based flow control versus a stall signal.
- Synchronous block RAM read: address in on one edge, data out after it.
- Why resets are kept off the data path.
- Two's complement sign extension.

## Updated in step 5

Two things on this page changed once Vivado had its say (commit `7492526`, story in
[05](05-synthesis.md)):

- The multiplier signal now carries a `use_dsp` hint. Without it Vivado built the
  multipliers from LUTs.
- The `x` RAM moved out of this file into `hw/rtl/sdp_ram.sv`, instantiated with
  `keep_hierarchy`. Inline, a DSP absorbed its read register.

The ports, the stage table and the latency above are unchanged.

## Next

Step 3: prove it bit-exact against NumPy.
