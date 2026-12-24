# 06: Docs, comment fixes, wrap-up

**Date:** 2026-12-24 · **Branch:** `matvec-v1`

## Goal of this step

Make the written record match the code, and leave the branch in a state where someone
else (or me in a month) can reproduce every number.

## What changed

- **`docs/architecture.md`:** rewritten "what exists today", the group-sum contract, the
  pipeline table, why the float scales stay on the ARM, what was verified in simulation,
  and what Vivado built with its caveats.
- **`runtime/src/matvec.h`** (comments only): `matvec_int8_ref()` sums per *row*. The
  engine now sums per *group*. The old comment claimed they match exactly; they match
  only with one group per row. No C code changed.
- **`scripts/export_quantized.py`** (docstring only): the plan now states the group-size
  rule, the beat layout the engine reads, and that the engine returns unscaled int32
  group sums.

## State of the branch

| Check | Tool | Result |
|---|---|---|
| `make` in `hw/tb`, from a fresh clone | Verilator 5.054, NumPy 2.5.5 | PASS, exit 0 |
| `make lint` | Verilator 5.054 `-Wall` | clean |
| int32 outputs compared, `LANES = 16` | testbench | 59,999, 0 mismatches |
| int32 outputs compared, `LANES = 8` | testbench | 101,024, 0 mismatches |
| `sdp_ram` reads checked | testbench | 21,027, 0 mismatches |
| Deliberate bugs caught | testbench | 4 of 4 |
| Out-of-context build at 5.000 ns | Vivado 2025.2 | 16 DSP48E2, 2 RAMB36, WNS +2.317 ns |

None of these are board results.

## How to reproduce everything

On the Mac (or any machine with Verilator ≥ 5.0 and NumPy):

```bash
cd hw/tb
make          # vectors, build, sdp_ram test, full regression at 16 and 8 lanes
make lint
make trace    # writes tb_matvec_int8.vcd for the stories15M-shaped case
```

On the PC with Vivado, from the repo root:

```bash
source /tools/Xilinx/2025.2/Vivado/settings64.sh
vivado -mode batch -source hw/scripts/synth_ooc.tcl -tclargs 5.000
cat hw/build/ooc/summary.txt
```

## Where this differs from the original task notes

1. **A second RTL module, `sdp_ram`.** The notes describe a single module. Vivado would
   not keep `x` in block RAM next to DSPs without a hierarchy boundary. The engine's
   ports, pipeline and latency are as specified.
2. **A `use_dsp` hint.** The notes say "inferred, not instantiated". It still is, but
   Vivado needed the hint to choose DSPs for 8×8 multiplies.
3. **Nine stall profiles instead of three.** The full 3×3 cross of input and output
   stall rates, a superset of what was asked.
4. **Vivado was actually run.** The notes expected it to be marked "not run" on the Mac.
5. **The `Error-LIFETIME` failure was not reproduced.** Verilator here is 5.054, which
   accepts the old code. The fix is applied but unverified on 5.020.
6. **Extra checks:** an assertion that `x` is not written mid-run, and coverage counters
   that fail the run if backpressure never engaged.

## Open items for the next task (the AXI wrapper)

- The port paths are untimed today. `w_valid`, `y_ready` and the `cfg_*` inputs feed
  combinational logic before the first register. The wrapper must register its side.
- `cfg_*` must hold steady for a whole job and `x` must not be written during one. The
  wrapper is what will enforce that against software.
- Results cross to the ARM as one int32 per group: 12.5% of the weight bytes at
  `GS = 32`. Arithmetic, not a measurement. Worth measuring on the board.
- The x RAM is 512 beats deep, so rows up to 8,192 columns. Check the widest matrix
  input in each model against that (the FFN hidden width, not only `dim`) before
  relying on it. I have not checked it against real model files.
- The 200 MHz result is for the engine alone. The board starts at 100 MHz.

## What I would tell someone in an interview

- The design is a 10-stage pipeline with no internal stall, because flow control was
  moved to the entrance with a credit counter.
- I can prove it is bit-exact against an independent NumPy model on about 60,000 outputs
  under randomized backpressure, and I can show the test suite failing on four bugs I
  planted, including one that random testing alone would have missed.
- The first synthesis run produced zero DSPs, the second lost the block RAM, and my
  first fix for that was wrong. A one-variable experiment found the real cause.
