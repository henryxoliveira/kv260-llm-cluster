# kv260-llm-cluster

LLM inference on a cluster of four AMD Kria KV260 FPGA boards, built from scratch: my own matrix-vector engine in SystemVerilog, a C runtime on the ARM cores, and gigabit Ethernet between the boards.

**Status, December 2026:** the engine passes simulation and meets timing at 200 MHz in Vivado. It hasn't run on a board yet, and nothing generates text yet.

## Why

A laptop CPU will beat this cluster. I knew that going in. I'm a CS student who wanted to learn hardware design by building something I care about, and to see for myself why LLM inference looks the way it does.

At batch size 1, generating a token means streaming every weight in the model through the compute units once. That makes decode a memory bandwidth problem:

```
tokens/sec  ≲  memory bandwidth ÷ bytes of weights read per token
```

The questions I'm building toward: how close can a custom datapath get to that ceiling, what eats the gap, and what do pipeline and tensor parallelism cost over cheap Ethernet?

## What works today

[`hw/rtl/matvec_int8.sv`](hw/rtl/matvec_int8.sv) computes the inner loop of llama2.c's quantized matmul. It takes 16 int8 weights per clock, multiplies them against activations held in block RAM, and emits one int32 per quantization group. The ARM applies the float scales afterward in the same order as `runq.c`, so the fabric stays integer-only and can be checked bit for bit.

- 10-stage pipeline with no internal stalls. Flow control is a credit counter at the input.
- Matrix shape and group size are runtime settings. One build handles stories15M (group size 32) and stories110M (64).
- One multiplier per DSP48E2, with the pipeline registers inside the slice.

| What | Result | Tool |
|---|---|---|
| Bit-exact against NumPy | 59,999 outputs at 16 lanes, 101,024 at 8 lanes, 0 mismatches | Verilator 5.054 |
| Throughput, no backpressure | a beat accepted every clock; 576 beats in 586 cycles on a stories15M-shaped matrix | Verilator 5.054 |
| Planted bugs caught | 4 of 4 | Verilator 5.054 |
| Resources | 16 DSP48E2, 2 RAMB36, 371 LUTs, 362 flip-flops | Vivado 2025.2 |
| Timing at 200 MHz | met, +2.317 ns worst slack | Vivado 2025.2 |

These are simulation and standalone (out-of-context) synthesis numbers for the K26 part. There are no board measurements yet.

The tests cover real model shapes, worst-case values, 48 random shapes, mid-job resets, and random stalls on both ports. Design notes are in [`docs/architecture.md`](docs/architecture.md). [`docs/journal/`](docs/journal/) is a step-by-step log, including the Vivado run that came back with zero DSPs.

## Next

1. Wrap the engine in AXI-Stream and AXI-Lite, feed it from AXI DMA, and build a bitstream for the KV260.
2. Measure real PL↔DDR DMA throughput on the board. That number becomes the ceiling everything else is judged against.
3. Port the llama2.c runtime to the A53 cores for a CPU baseline.
4. Run stories15M through the engine on one board.

## Roadmap

| Phase | Goal | Status |
|---|---|---|
| 0 | Board bring-up, AXI DMA loopback, measured DMA throughput | in progress |
| 1 | Pure-C inference on the A53s as a CPU baseline (stories15M, then 110M) | not started |
| 2 | Matvec engine in the fabric with int8 weights (stories110M) | engine done in simulation; board run pending |
| 3 | Pipeline parallelism over Ethernet, 2 then 4 boards | not started |
| 4 | Tensor parallelism on 4 boards (TinyLlama 1.1B) | not started |
| 5 | Stretch: int4, speculative decoding, networking in the fabric | not started |

Each phase ends with a git tag and measured numbers in [`bench/results.md`](bench/results.md), following the method in [`bench/README.md`](bench/README.md): fixed prompt and seed, 256 tokens, median of 5 runs, prefill and decode reported separately.

## How it fits together

Planned single-board design. Only the engine in the middle exists so far.

```
DDR4 ──AXI DMA──► int8 weights ──► 16 × DSP multiply ──► adder tree ──► accumulator ──► int32 per group ──► ARM
                                          ▲
                              activations in block RAM
```

- The fabric does matvec and nothing else, because that's where almost all the bytes are at batch 1. Attention, softmax, the tokenizer and sampling stay on the ARM cores.
- Weights stream from DDR and are never stored on chip. Activations are small and reused by every row, so they live in block RAM.
- Networking stays on the ARM side with plain sockets. Ethernet in the fabric would cost months before I learned anything about inference.
- Pipeline parallelism splits the model by layers across boards. A bigger model fits, but at batch 1 only one board works at a time.
- Tensor parallelism splits every weight matrix across all boards so they stream at once. The cost is a sync over Ethernet on every layer. The payloads are tiny, so I expect latency per message to matter more than bandwidth, and measuring that is one of the main goals.

## Hardware

| | Per board | Cluster of 4 |
|---|---|---|
| SoC | Zynq UltraScale+ MPSoC (K26 SOM), quad Cortex-A53, Ubuntu 24.04 | 16 cores |
| Fabric | 117K LUTs, 1,248 DSP slices, 144 block RAMs, 64 UltraRAMs | 4× |
| DRAM | 4 GB DDR4-2400, ~19.2 GB/s theoretical peak | 16 GB, ~76.8 GB/s |
| Network | Gigabit Ethernet | unmanaged gigabit switch |

## Theoretical ceilings

Upper bounds from theoretical DDR bandwidth ÷ weight size. These are not results, and real numbers will be lower. The fabric shares DDR with the CPU, so the measured DMA throughput from phase 0 will replace the 19.2 GB/s used here.

| Setup | Weights | Ceiling |
|---|---|---|
| 1 board, stories110M fp32 | ~440 MB | ~44 tok/s |
| 1 board, stories110M int8 | ~110 MB | ~175 tok/s |
| 4 boards pipeline, TinyLlama int8 | ~1.1 GB | ~17 tok/s |
| 4 boards tensor-parallel, TinyLlama int8 | ~1.1 GB | ~70 tok/s before network overhead |

## Run the tests

Needs Verilator 5.0 or newer and Python 3 with NumPy.

```bash
cd hw/tb
make          # generate vectors, build, run the full regression
make lint     # RTL with all warnings as errors
make trace    # waveform for one case
```

With Vivado installed, from the repo root:

```bash
vivado -mode batch -source hw/scripts/synth_ooc.tcl -tclargs 5.000
```

## Layout

```
hw/rtl/       SystemVerilog: matvec_int8, sdp_ram
hw/tb/        testbenches, NumPy golden model, Makefile
hw/scripts/   Vivado TCL
runtime/      C runtime (early) and socket helpers
scripts/      model download; int8 export (planned, stub only)
bench/        benchmark method; results table (empty until board runs)
docs/         architecture, journal, board setup
```

## Models

- stories15M and stories110M from [karpathy/llama2.c](https://github.com/karpathy/llama2.c). Weights are MIT ([karpathy/tinyllamas](https://huggingface.co/karpathy/tinyllamas)), trained on [TinyStories](https://huggingface.co/datasets/roneneldan/TinyStories) (CDLA-Sharing-1.0).
- [TinyLlama-1.1B](https://github.com/jzhang38/TinyLlama), Apache-2.0.

Weights are fetched by `scripts/download_models.sh` and never committed.

## Credits

- [karpathy/llama2.c](https://github.com/karpathy/llama2.c) for the runtime starting point and the stories models
- [TinyLlama](https://github.com/jzhang38/TinyLlama) for the 1.1B model
- AMD's Kria KV260 and K26 SOM documentation
