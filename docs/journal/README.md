# Dev journal

A lab notebook for the work in this repo, one entry per step. It is more granular than
[`docs/devlog/`](../devlog/), which gets one polished post per phase.

Rules for entries:

- Every number names the tool that printed it. Anything not measured says so.
- Simulation results are simulation results. They are never board results.
- Each entry ends with the concepts worth being able to explain out loud.

Entries are drafted during the working session and are mine to edit afterwards.

## Task: matvec engine v1 (branch `matvec-v1`)

Turn the starter `hw/rtl/matvec_int8.sv` into the first engine that will go on the board:
16 int8 MACs per clock, one int32 per group (matching llama2.c's `runq.c`), no stalls
between rows or groups. Simulation and synthesis only.

| Step | What | Status | Entry |
|---|---|---|---|
| 1 | Setup, tool check, baseline run, testbench fix | done | [01](01-setup-and-testbench-fix.md) |
| 2 | Rewrite the RTL: S0–S10 pipeline, credit backpressure | not started | |
| 3 | Verification: NumPy golden vectors, new testbench, Makefile | not started | |
| 4 | Deliberate bugs: prove the tests can fail | not started | |
| 5 | Synthesis script and timing check in Vivado | not started | |
| 6 | Docs, comment fixes, final report | not started | |
