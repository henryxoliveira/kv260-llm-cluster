# 05: Synthesis, placement, routing, and a timing check at 200 MHz

**Date:** 2026-12-24 · **Branch:** `matvec-v1` · **Commits:** `7492526` (RTL), `ced5a5a` (script)

Every number here was printed by Vivado 2025.2 running `hw/scripts/synth_ooc.tcl` on my
Ubuntu 24.04 PC, part `xck26-sfvc784-2LV-c`, out of context, 5.000 ns clock. **These are
not board results**, and not results for a full design.

## Goal of this step

Find out what the RTL actually turns into, and whether it meets 200 MHz. The expectation
going in: 16 DSP48E2, 2 RAMB36, multiplier registers inside the DSPs, WNS ≥ 0.

## How it was run

Vivado is on the PC, not the Mac. The RTL and script were copied over SSH into a fresh
folder under `/tmp` on the PC (nothing was pushed, and no existing checkout there was
touched), built, and the reports copied back into `hw/build/ooc/`, which git ignores.
File hashes were compared on both sides before each run.

```bash
vivado -mode batch -source hw/scripts/synth_ooc.tcl -tclargs 5.000
```

A run takes about 55 seconds.

## Final result

```
SUMMARY matvec_int8 @ 5.000 ns (200.0 MHz): LUT=371 FF=362 BRAM=2 RAMB36 DSP=16 WNS=2.317 ns WHS=0.041 ns  timing MET
```

- 16 × DSP48E2, each with `AREG=2 BREG=1 MREG=1 PREG=1`
- DSP pipelining DRC warnings (`DPIP` / `DPOP`): 0
- Matches the expectation. It took five runs to get there.

## The road there

| Run | What changed | DSP | RAMB36 | LUT | FF | WNS |
|---|---|---|---|---|---|---|
| 1 | RTL as first written | 0 | 2 | 1,361 | 1,130 | +1.383 ns |
| 2 | `use_dsp` hint on the multiplier | 16 | 0 | 1,820 | 373 | +1.162 ns |
| 3 | + RAM read register moved to the address | 16 | 0 | 1,815 | 421 | +1.882 ns |
| E1 | address-register RAM, **no** hint (diagnostic) | 0 | 0 | 2,806 | 1,305 | +1.450 ns |
| E2 | hint + RAM in its own module (final design) | 16 | 2 | 371 | 362 | +2.317 ns |

Timing was met in every run. The problem was never speed. It was *what the logic was
built from*.

### Run 1: zero DSPs

Vivado built every 8×8 multiplier out of LUTs and carry chains. A DSP48E2's multiplier is
27×18 bits, an 8×8 multiply uses a corner of it, and Vivado's default judgment is that a
multiply that small is cheaper in LUTs. A sensible default when DSPs are scarce. Here
there are 1,248 of them and the design wants the hardened, pre-pipelined multiplier.

**Fix:** `(* use_dsp = "yes" *)` on the one signal the multiply drives. This is still
inference. Nothing is instantiated and simulators ignore it. It goes on that signal and
not on the module, because on the module it would pull the adder tree and accumulator
into DSPs too.

### Run 2: sixteen DSPs, zero block RAM

The multipliers moved into DSPs, and the `x` RAM turned into 1,207 LUTs. Vivado said why:

```
WARNING: [Synth 8-6849] Infeasible attribute ram_style = "block" set for RAM
"matvec_int8/x_mem_reg", trying to implement using LUTRAM
```

The DSP mapping table showed `(A''*B'')'`: two input registers absorbed on each side. On
the `x` side the second one was the RAM's own read register. A block RAM can only do a
registered read, so with its register taken it could not be a block RAM.

Two optimizations were competing for the same flip-flops, and DSP inference runs first.

### Run 3: my wrong fix

My idea: a block RAM read needs one register, and it can be drawn on the data output or
on the address input. Put it on the address, away from the DSPs, and nothing can take it.

Result: `BREG=1` (the DSP no longer took it), and **still no block RAM**, same warning.

I had changed something, seen the same symptom, and still did not know the cause.

### E1 and E2: one variable at a time

So I ran two controlled experiments in parallel, on scratch copies outside the repo:

- **E1:** the address-register RAM style with the DSP hint *removed*. Block RAM still
  failed. So Vivado 2025.2 does not infer block RAM from that coding style here at all.
  Run 3 had swapped one cause for a different one.
- **E2:** the standard data-register RAM, moved into its own small module and
  instantiated with `keep_hierarchy`. 16 DSPs and 2 RAMB36.

`keep_hierarchy` tells Vivado not to optimize across the module boundary. The read
register is inside the fence and the DSPs are outside it.

E1 is the experiment I should have run before run 3. It changes exactly one thing.

## What changed in the repo because of this

- `hw/rtl/sdp_ram.sv`: new, about 20 lines of logic. Simple dual-port block RAM.
- `hw/tb/tb_sdp_ram.sv`: its testbench (repo rule: every RTL module gets one).
  21,027 reads checked, 0 mismatches, Verilator 5.054. Two deliberate RAM bugs (reading
  the wrong address; never writing address 0) both made it fail.
- `matvec_int8.sv`: instantiates the RAM, carries the `use_dsp` hint, and has a new
  assertion that `x` is never written during a run.
- **Unchanged:** the engine's ports, pipeline stages and latency.

After the change the full regression gave the same counts as step 3 (59,999 and 101,024
outputs, 0 mismatches), and all four deliberate bugs from step 4 were re-run against the
final RTL and caught again with the same failure counts.

## The worst path

All ten worst setup paths are the same kind:

```
u_x_ram/mem_reg_0 (RAMB36E2 clock-to-out)  ->  g_lane[4] DSP B input register
slack +2.317 ns, data path 2.078 ns, 0 logic levels
```

There is no logic on it at all. It is the block RAM's clock-to-output time plus the wire
to the DSP column. If it ever became critical, the block RAM has an optional output
register that would split it, at the cost of one more pipeline stage. Not needed at
200 MHz.

## What this result does not tell me

- **Port paths are untimed.** Vivado reports 303 input ports with no input delay and 35
  outputs with no output delay. Nothing is on the other side of the ports yet, so WNS
  covers register-to-register paths inside the engine only. `w_valid` → `w_fire` →
  counters and `y_ready` → FIFO pop are real paths the AXI wrapper will have to close.
- **Clock skew is not modeled.** Out of context there is no real clock buffer, and
  Vivado says so (`Timing 38-242`).
- **Nothing about a full design**, with the Zynq PS, DMA and interconnect competing for
  routing.

## Other warnings, read and understood

| Warning | Meaning | Verdict |
|---|---|---|
| `Synth 8-7129` on `cfg_row_beats[9]`, `cfg_group_beats[9]` | The top config bit drives nothing | Expected. That bit is set only for the value 512, and `512 − 1` has the same low 9 bits as `0 − 1`. Now explained in an RTL comment |
| `Synth 8-3936` on `s1_w_word_reg` | A 128-bit register "trimmed to 8 bits" | Each DSP absorbs its own 8-bit slice |
| `RTSTAT-10`, 35 nets with no routable loads | Unused outputs of the FIFO's LUT RAM primitives | Harmless |
| `Route 35-198` × 100, `DRC 23-814` | Ports have no pin locations; some DRCs skipped | Normal for out of context |

## Concepts to be able to explain

- Out-of-context synthesis: what it answers and what it cannot.
- DSP48E2 internal registers (A/B, M, P) and why absorbing pipeline registers into them
  matters.
- Inference versus instantiation, and attributes as hints (`use_dsp`, `ram_style`,
  `keep_hierarchy`).
- Why a block RAM read must be registered.
- WNS and WHS: setup slack and hold slack.
- Controlled experiments: change one variable.

## Next

Step 6: docs and the final report. After that, the next task is the AXI wrapper.
