# 04: Deliberate bugs — proving the tests can fail

**Date:** 2026-12-24 · **Branch:** `matvec-v1` · **No commit** (nothing broken is kept)

All results here are from `make` in `hw/tb` under Verilator 5.054, run against a
deliberately broken copy of the RTL. Simulation only.

## Goal of this step

A test suite that has only ever passed has proved nothing about itself. Each bug below is
one a real person could plausibly write. If the suite passes with the bug in, the suite
is the thing that is broken.

## Method

Each bug is a **one-line change** applied to a copy of `matvec_int8.sv` in a scratch
directory outside the repo. The suite is pointed at the copy with `make RTL=<copy>`. The
working tree never contains a broken file, so it cannot be committed by accident.
`git status` was clean after all four runs.

## Results

| # | Bug | Suite result | First thing that caught it |
|---|---|---|---|
| 1 | `x` address restarts at the end of each **group** instead of each row | **FAILED** (bug caught) | Data mismatch at `real_n288_gs32` row 0 group 1 |
| 2 | `w_ready` tied high | **FAILED** (bug caught) | Assertion `a_credits_bounded`: outstanding (17) exceeds FIFO_DEPTH |
| 3 | Adder tree output two bits too narrow | **FAILED** (bug caught) | Data mismatch at `extreme_neg128_x_neg128`: got 0, expected 134,217,728 |
| 4 | `x` multiplier operand declared unsigned | **FAILED** (bug caught) | Data mismatch at `real_n288_gs32` row 0 group 0 |

### Bug 1: x address restarts per group

```diff
- beat_in_row <= s0_last_in_row   ? '0 : beat_in_row + ADDR_W'(1);
+ beat_in_row <= s0_last_in_group ? '0 : beat_in_row + ADDR_W'(1);
```

This recreates the starter's flaw: every group multiplies against the first group of `x`.

- `LANES = 16`: 306 of 594 jobs failed, 46,585 mismatches.
- `LANES = 8`: 360 of 594 jobs failed, 75,047 mismatches.
- Group 0 of every row is still **correct**, and the mismatches start at group 1. That
  pattern points straight at the cause.
- The extremes category still **passes**. It has one group per row, where "end of group"
  and "end of row" are the same moment. No single category catches everything.

### Bug 2: w_ready tied high

```diff
- assign w_ready = (outstanding < COUNT_W'(FIFO_DEPTH));
+ assign w_ready = 1'b1;
```

- Nothing fails in the no-stall profile, correctly: with a consumer that is always
  ready, backpressure is never needed. The bug is caught in the next profile
  (`w_valid` idle 0%, `y_ready` low 30%).
- The assertion stops the run at the first violation. To see whether the data check
  would also catch it, I reran with assertions allowed to continue
  (`+verilator+error+limit+100000000`). It did: 8 data mismatches, then
  `TIMEOUT in random_05: only 88 of 120 results`. Results were overwritten in the full
  FIFO and never came out.
- So this bug is caught three independent ways: the assertion, wrong data, and missing
  results.

### Bug 3: adder tree two bits too narrow

```diff
- assign s8_beat_sum = g_tree[TREE_LEVELS-1].sum_q[0];
+ assign s8_beat_sum = BEAT_SUM_W'($signed(g_tree[TREE_LEVELS-1].sum_q[0][BEAT_SUM_W-3:0]));
```

- `LANES = 16`: **only 18 of 594 jobs failed**, all in the extremes category. All
  31,851 random outputs still matched, and so did every real shape.
- `LANES = 8`: 54 of 594 failed (extremes, plus some real and edge cases).
- This is the most important result of the step. Random data almost never produces a
  beat sum large enough to need the top two bits, so **random testing alone would have
  shipped this bug**. The all −128 and all 127 × −127 cases exist for exactly this.

### Bug 4: unsigned multiplier operand

```diff
- logic signed [ELEM_W-1:0]    s2_x_elem;
+ logic        [ELEM_W-1:0]    s2_x_elem;
```

One missing keyword. In SystemVerilog, if either operand of a multiply is unsigned, the
whole multiply is unsigned.

- `LANES = 16`: 558 of 594 jobs failed, 50,198 mismatches.
- `LANES = 8`: 558 of 594 failed, 67,778 mismatches.
- The identity category still **passes**: its `x` is 1, 2, 3, ..., all positive, and for
  positive values signed and unsigned agree.

## Re-run after step 5

The RTL changed in step 5, so these results were stale. All four bugs were applied again
to the final RTL and all four were caught again, with the same failure counts as above
(306 / 360, assertion at outstanding = 17, 18 / 54, 558 / 558).

## What this step taught me

- **Different tests catch different bugs.** Extremes miss bug 1. Identity misses bug 4.
  Random misses bug 3. The no-stall profile misses bug 2. Remove any one category and
  one of these bugs gets through.
- **Assertions fail at the cause.** For bug 2 the assertion fired on the exact cycle the
  rule was broken. The data check noticed later, as a wrong number with no obvious
  reason.
- **A pass needs a matching fail to be worth anything.**

## Concepts to be able to explain

- Mutation testing: judging a test suite by whether it detects injected faults.
- Why corner-case (directed) tests and random tests complement each other.
- Signed versus unsigned expression rules in SystemVerilog.
- Assertions as executable documentation of an invariant.

## Next

Step 5: synthesis, placement and routing in Vivado, and a timing check at 200 MHz.
