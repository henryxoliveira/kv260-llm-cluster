# 01: Setup, tool check, baseline run, testbench fix

**Date:** 2026-12-24 · **Branch:** `matvec-v1` (cut from `main` at `9f73a30`, working tree clean) · **Commit:** `a5d5d5f`

## Goal of this step

Know exactly what the starting point is before changing any hardware: which tools exist,
whether the starter testbench runs, and what the starter engine actually does.

## Tools on the Mac

| Tool | Before | After | How |
|---|---|---|---|
| Verilator | not installed | 5.054 (`verilator --version`) | `brew install verilator` |
| NumPy | not installed | 2.5.5 (`python3 -c "import numpy"`) | `brew install numpy` |
| Python | 3.15.2 (Homebrew) | same | |
| Vivado | not installed | not installed | lives on the Ubuntu PC |

Notes:

- Homebrew's Python refuses a plain `pip install` (it is marked externally managed), which
  is why NumPy came from `brew`. That pulled in `gcc` 16.2.0 and `openblas` 0.3.34 as
  dependencies, roughly 540 MB together.
- Verilator has to be 5.0 or newer because the testbench uses `--timing` (delays and
  `@(posedge clk)` in plain SystemVerilog). Ubuntu 22.04's apt package is too old.

## Baseline: the starter testbench as committed

Ran `make` in `hw/tb` on the untouched starter.

- **Result on Verilator 5.054: it compiles and passes.** Output:
  `PASS: 16 rows x 48 cols matched golden model`, exit code 0.
- The task notes predicted an `Error-LIFETIME` compile failure. That is reported for
  Verilator 5.020. **I did not reproduce it**, because 5.020 is not installed anywhere I
  ran. On 5.054 the `repeat` form is accepted.

## The fix

In the timeout branch of the testbench:

```systemverilog
// before
repeat (10_000) @(posedge clk);

// after
for (int timeout_cycle = 0; timeout_cycle < 10_000; timeout_cycle++)
    @(posedge clk);
```

Why it matters: `repeat (N)` needs a hidden counter. Inside `fork ... join_any`, each
branch is its own thread that can outlive the block that spawned it, so the simulator has
to decide where that hidden counter lives and for how long. 5.020 refuses to guess. A
`for` loop that declares its own variable makes the lifetime explicit.

Applied even though 5.054 doesn't need it, so the file builds on both. Whether it really
fixes 5.020 is **unverified** until it is built there.

After the fix: `make` exit code 0, same `PASS` line.

## Something that bit me

My first version of the explanatory comment had a line that *began* with the word
"Verilator". The build failed:

```
%Error-BADVLTPRAGMA: tb_matvec_int8.sv:147:17: Unknown verilator comment
```

Verilator reads any comment starting with its own name as a directive, like
`// verilator lint_off WIDTH`. Rewording the comment fixed it.

## Warnings in the baseline build

Counted from the Verilator 5.054 log after the fix:

| Warning | Count | Where |
|---|---|---|
| `PROCASSINIT` | 3 | testbench |
| `BLKSEQ` | 2 | testbench |
| `WIDTHTRUNC` | 1 | testbench |
| `TIMESCALEMOD` | 1 | `hw/rtl/matvec_int8.sv` |

The Makefile passes `-Wall -Wno-fatal`, so warnings print but never fail the build. That
is how seven warnings coexist with a `PASS`. The new Makefile needs a lint target where
RTL warnings are fatal.

## What the starter engine does, from reading it

- `x` is written into an on-chip RAM, then weights stream in 8 int8 per beat over
  valid/ready.
- Three stages: register the beat and read `x`; do all multiplies and the whole adder
  tree in one combinational block; accumulate.
- One int32 result per **row**.

Why that is not enough for the board (reasons from the task notes, confirmed by reading
the code, not measured by me):

1. **Wrong output shape.** `runq.c` sums each group of `GS` elements in int32 and applies
   float scales per group, so the hardware must emit one int32 per group. The starter's
   `col_idx` is both the `x` address and the end-of-result counter, so it cannot do
   groups by configuration alone.
2. **It stalls after every result.** `w_ready` drops until the result is taken. The task
   notes quote 40% utilization at 2 beats per result. I have not measured that number.
3. **Long critical path.** Multiplies and the adder tree sit between one pair of
   registers, so the DSP slices' internal pipeline registers go unused.

## Decisions made in this step

- **Stall profiles:** the regression will run the full 3×3 cross of `w_valid` and
  `y_ready` stall rates (0%, ~30%, ~80%) instead of three matched pairs. Fast input with
  slow output is the combination that fills the output FIFO.
- **Vivado:** I have an SSH session open to the PC, so the aim is to really run synthesis
  there rather than mark it "not run". Not attempted yet.
- **Phase marker:** `CLAUDE.md` says Phase 0 is current and this is Phase 2 work. Left
  the marker and the roadmap alone.

## Concepts to be able to explain

- **valid/ready handshake:** a beat transfers only on a clock edge where both are high.
  Once `valid` is high, the data must hold still until `ready`.
- **Variable lifetime in `fork`:** static versus automatic storage, and why a forked
  thread cannot borrow a variable that may disappear.
- **Golden model:** an independent, trusted computation of the expected answer. The
  starter computes it inside the testbench; the rewrite moves it to NumPy so the
  testbench only compares.
- **Lint warnings versus errors:** `-Wno-fatal` trades safety for convenience.

## Next

Step 2: rewrite `hw/rtl/matvec_int8.sv` with the new port list and the S0–S10 pipeline.
