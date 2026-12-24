# 03: Verification against a NumPy golden model

**Date:** 2026-12-24 · **Branch:** `matvec-v1` · **Commit:** `f9b5cfc`

All numbers on this page were printed by the testbench running under Verilator 5.054 on
the Mac, with vectors from NumPy 2.5.5 at seed 1. **They are simulation results, not
board results.**

## Goal of this step

Show the engine is bit-exact, under backpressure, across shapes, with expected values
that the testbench did not compute.

## How it is put together

```
gen_vectors.py (NumPy) ──► vectors/lanes16/*.hex ──► tb_matvec_int8.sv ──► PASS / FAIL
                           vectors/lanes8/*.hex       (reads and compares only)
```

The whole golden model is one line:

```python
y = (W.astype(np.int32) * x.astype(np.int32)).reshape(d, n // GS, GS).sum(axis=2)
```

The testbench has three parts and each variable has exactly one writer:

- **Main sequence:** loads a case, drives `x` and `W`, waits for results.
- **Monitor:** the only code watching the handshakes. Checks `y_data` and `y_last` on
  every result, and counts cycles.
- **`y_ready` driver:** random backpressure.

Every DUT input is driven with a nonblocking assignment, so the DUT sees a change on the
edge after the testbench makes it, as if a real register were driving it.

## Cases

| Category | Cases | What it is for |
|---|---|---|
| Real shapes | `n=288 GS=32`, `n=768 GS=32`, `n=768 GS=64`, `n=2048 GS=64` | The shapes stories15M, stories110M and TinyLlama will use |
| Extremes | all −128 × all −128; all 127 × all −127; widest row, one group per row | The only cases that reach the top bits of the tree and accumulator |
| Identity | `W = I`, `x = 1, 2, 3, ...` at `n=64 GS=64` and `n=96 GS=32` | Lane-order and address bugs show up as a readable pattern |
| Edge shapes | one row; one group per row; one beat per group; 1×1×1; 40 one-beat rows; one widest row | Counter boundary conditions |
| Random | 48 shapes, 4 data styles | Everything else |
| Mid-job reset | 4 abort points per profile, each followed by a clean job | Reset really empties the engine |

Every case runs under a **3×3 cross** of stall rates: `w_valid` idle 0% / 30% / 80% and
`y_ready` low 0% / 30% / 80%. The task asked for three profiles applied independently to
both sides; the cross is a superset. The reason is that fast input with slow output is
what fills the FIFO, and three matched pairs would never produce it.

Within a profile, all 62 cases run back to back with no reset in between, each with a
different config. That is the "several jobs in a row" requirement.

## Results

Command: `make` in `hw/tb`, from a clean state. Exit code 0.

| | `LANES = 16` | `LANES = 8` |
|---|---|---|
| Jobs run | 594 | 594 |
| Jobs failed | 0 | 0 |
| int32 outputs compared against NumPy | **59,999** | **101,024** |
| Mismatches | 0 | 0 |
| Unexpected results | 0 | 0 |
| Mid-job resets | 36 | 36 |
| Longest run of jobs with no reset | 63 | 63 |
| Cycles `w_ready` was held low | 22,698 | 56,345 |
| Cycles the output FIFO was full | 3,319 | 9,627 |

Per category at `LANES = 16`: real shapes 36 jobs / 17,280 outputs; extremes 18 / 54;
identity 18 / 3,168; edge shapes 54 / 720; random 432 / 31,851; clean job after reset
36 / 5,481. All PASS.

The last two rows of the table are **coverage**, and they matter as much as the zeros.
A regression where `w_ready` never went low has not tested the credit logic at all, no
matter how many numbers matched. The testbench now fails if either counter is zero.

## Throughput

Measured in the no-stall profile, `LANES = 16`, from the first weight beat to the last
result taken. The limit was `beats + 16`.

| Case | Beats per result | Beats | Cycles | Utilization | `w_ready` low |
|---|---|---|---|---|---|
| `n=288 GS=32` | 2 | 576 | 586 | 98.3% | 0 cycles |
| `n=768 GS=32` | 2 | 1,152 | 1,162 | 99.1% | 0 cycles |
| `n=768 GS=64` | 4 | 1,152 | 1,162 | 99.1% | 0 cycles |
| `n=2048 GS=64` | 4 | 3,072 | 3,082 | 99.7% | 0 cycles |

Every one of the 66 no-stall jobs took exactly `beats + 10` cycles. The missing fraction
is the fixed 10-cycle pipeline latency, paid once per job, so short jobs look worse
(a 6-beat job measures 37.5%). The engine accepted a beat on every single clock:
`w_ready` was never low in this profile.

The starter's 40% at two beats per result is the figure quoted in the task notes. I did
not re-measure the starter, so I am not claiming a measured before/after ratio.

## One beat, cycle by cycle

From the waveform of `real_n288_gs32` (`make trace`), with T = the clock edge that
accepts the first weight beat:

| Edge | What the waveform shows |
|---|---|
| T | `w_valid` and `w_ready` both high: beat 0 is accepted |
| T+1 … T+8 | The `1` in `valid_q` walks from bit 1 up to bit 8 |
| T+8 | `s8_beat_sum` = 7086: beat 0's 16-element dot product leaves the tree |
| T+9 | `s9_acc` = 7086: the accumulator **loaded** it (first beat of the group) |
| T+10 | `s9_acc` = 8626 = 7086 + 1540, and `s9_result_valid` = 1 |
| T+11 | `fifo_count` = 1, `y_valid` = 1, `y_data` = 8626, taken on this edge |

8626 is the first value NumPy wrote to `real_n288_gs32.y.hex` (`000021b2`).

## Things that went wrong on the way

- The first build failed because Verilator could not write into `obj_dir/lanes16/`. The
  nested build directory has to exist first; the Makefile now creates it.
- With warnings fatal, the testbench tripped `UNUSEDSIGNAL` on two task arguments that
  are plain `int` array indexes (their upper bits really are unused). That is the one
  lint waiver in the project. It is in the testbench, scoped to those two arguments,
  with the reason in a comment. The RTL has none.
- **The suite passed on its first run.** That is exactly when to distrust a test, which
  is what step 4 is for.

## Re-run after step 5

Step 5 changed the RTL (DSP hint, RAM in its own module). The full regression was run
again afterwards from a clean build and printed the same counts as the table above:
59,999 and 101,024 outputs, 0 mismatches, every no-stall job at `beats + 10` cycles. The
new `tb_sdp_ram` also runs as part of `make` now: 21,027 reads checked, 0 mismatches.

## Concepts to be able to explain

- Golden model, and why it must be independent of the design.
- Why backpressure testing matters: handshake bugs hide when both sides are always ready.
- Coverage versus correctness: "nothing failed" is only meaningful if the hard cases ran.
- Nonblocking assignment in testbenches, and the race it avoids.
- Latency versus throughput: 10 cycles of latency, one beat per cycle of throughput.

## Next

Step 4: break the RTL on purpose and confirm the suite notices.
