// matvec.h — CPU matrix-vector kernels.
//
// These serve two purposes:
//   1. A working CPU fallback, so the runtime can run before the FPGA engine exists.
//   2. A CPU reference for the engine's integer arithmetic: matvec_int8_ref()
//      does the same int8 × int8 products and int32 sums as
//      hw/rtl/matvec_int8.sv, over row-major W.
//
//      The shapes differ, though. The engine emits one int32 per GROUP of GS
//      elements (what llama2.c's runq.c needs before it applies the float
//      scales); this function emits one int32 per ROW. So:
//        - with one group per row (cfg_group_beats == cfg_row_beats), the
//          engine's output equals matvec_int8_ref() exactly;
//        - otherwise y[r] here equals the sum of row r's group outputs.
//      The bit-exact golden model for the RTL is hw/tb/gen_vectors.py (NumPy),
//      not this function. A grouped C reference does not exist yet.
#ifndef KVLLM_MATVEC_H
#define KVLLM_MATVEC_H

#include <stdint.h>

// y[rows] = W[rows][cols] · x[cols], all fp32. Same as llama2.c's matmul().
void matvec_f32(float *y, const float *W, const float *x, int rows, int cols);

// y[rows] = W[rows][cols] · x[cols] with int8 inputs and int32 accumulation.
// Same integer arithmetic as the hardware engine, but one sum per row where the
// engine gives one per group (see above). No scaling / dequant here.
void matvec_int8_ref(int32_t *y, const int8_t *W, const int8_t *x, int rows, int cols);

// Symmetric per-tensor quantization helpers (a starting point; per-group
// scales, like llama2.c's runq.c, come later).
float quantize_symmetric_int8(int8_t *out, const float *in, int n);  // returns scale
void  dequantize_int32(float *out, const int32_t *in, float scale, int n);

#endif
