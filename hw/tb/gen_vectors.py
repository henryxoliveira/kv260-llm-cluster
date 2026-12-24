#!/usr/bin/env python3
"""gen_vectors.py — golden model for hw/rtl/matvec_int8.sv.

Writes test vectors (inputs AND expected outputs) as hex files. The testbench
only reads these files and compares; it never computes an expected value
itself. That separation is the point: the expected numbers come from NumPy,
which shares no code and no assumptions with the RTL.

The whole golden model is one line (see `golden`):

    y = (W.astype(np.int32) * x.astype(np.int32)).reshape(d, n // GS, GS).sum(axis=2)

which is what llama2.c's runq.c matmul() computes before it applies the float
scales: one int32 sum per group of GS elements, per row.

Output files, in --out (default vectors/lanes<LANES>/):

    manifest.txt        line 1:  lanes <LANES> max_col_words <M> cases <N>
                        then one line per case:
                            <name> <category> <row_beats> <group_beats> <rows>
    <name>.x.hex        row_beats lines, one LANES-byte beat of x per line
    <name>.w.hex        rows * row_beats lines, W in row-major order
    <name>.y.hex        rows * (row_beats / group_beats) lines, int32 two's complement

A beat is printed as one hex number with element k in bits [8k+7:8k], so
element 0 is the RIGHTMOST two hex digits. That is the same packing the RTL
uses on w_data and x_wr_data.

Usage:
    python3 gen_vectors.py                  # LANES=16, seed 1
    python3 gen_vectors.py --lanes 8 --seed 7
"""
import argparse
import sys
from pathlib import Path

import numpy as np

# Category ids. The testbench uses these to report pass/fail per category.
CAT_REAL, CAT_EXTREME, CAT_IDENTITY, CAT_EDGE, CAT_RANDOM = range(5)

# Limits the testbench's fixed-size arrays impose on any single case.
TB_MAX_W_BEATS = 1 << 16
TB_MAX_RESULTS = 1 << 16

INT8_MIN, INT8_MAX = -128, 127


def golden(W: np.ndarray, x: np.ndarray, GS: int) -> np.ndarray:
    """Group sums of W @ x. Returns shape (d, n // GS), dtype int64."""
    d, n = W.shape
    y = (W.astype(np.int32) * x.astype(np.int32)).reshape(d, n // GS, GS).sum(axis=2)
    return y


def beats_to_hex(a: np.ndarray, lanes: int) -> list[str]:
    """Pack a flat int8 array into hex lines, `lanes` elements per line."""
    as_bytes = a.astype(np.int8).reshape(-1, lanes).view(np.uint8)
    # Element 0 must be the least significant byte, so print bytes reversed.
    return [bytes(beat[::-1]).hex() for beat in as_bytes]


class CaseWriter:
    def __init__(self, out_dir: Path, lanes: int, max_col_words: int):
        self.out_dir = out_dir
        self.lanes = lanes
        self.max_col_words = max_col_words
        self.manifest: list[str] = []
        self.outputs_per_category = [0] * 5
        self.names: set[str] = set()

    def add(self, name: str, category: int, W: np.ndarray, x: np.ndarray, GS: int) -> np.ndarray:
        d, n = W.shape
        lanes = self.lanes
        assert name not in self.names, f"duplicate case name {name}"
        assert W.dtype == np.int8 and x.dtype == np.int8
        assert x.shape == (n,)
        assert n % lanes == 0, f"{name}: n={n} is not a multiple of LANES={lanes}"
        assert GS % lanes == 0, f"{name}: GS={GS} is not a multiple of LANES={lanes}"
        assert n % GS == 0, f"{name}: GS={GS} does not divide n={n}"
        row_beats, group_beats = n // lanes, GS // lanes
        assert 1 <= row_beats <= self.max_col_words, f"{name}: row too wide"
        assert d * row_beats <= TB_MAX_W_BEATS, f"{name}: too many weight beats for the testbench"

        y = golden(W, x, GS)
        assert d * (n // GS) <= TB_MAX_RESULTS
        # The hardware result is int32. Prove the golden value fits before narrowing.
        assert y.min() >= -(2**31) and y.max() <= 2**31 - 1, f"{name}: golden value exceeds int32"

        (self.out_dir / f"{name}.x.hex").write_text("\n".join(beats_to_hex(x, lanes)) + "\n")
        (self.out_dir / f"{name}.w.hex").write_text("\n".join(beats_to_hex(W.reshape(-1), lanes)) + "\n")
        y_hex = [f"{int(v) & 0xFFFFFFFF:08x}" for v in y.reshape(-1)]
        (self.out_dir / f"{name}.y.hex").write_text("\n".join(y_hex) + "\n")

        self.manifest.append(f"{name} {category} {row_beats} {group_beats} {d}")
        self.outputs_per_category[category] += y.size
        self.names.add(name)
        return y

    def finish(self) -> None:
        header = f"lanes {self.lanes} max_col_words {self.max_col_words} cases {len(self.manifest)}"
        (self.out_dir / "manifest.txt").write_text("\n".join([header] + self.manifest) + "\n")


def random_int8(rng: np.random.Generator, shape, style: int) -> np.ndarray:
    """Random int8 data in one of four styles, so the tests aren't all 'white noise'."""
    if style == 0:      # full range, uniform
        a = rng.integers(INT8_MIN, INT8_MAX + 1, size=shape)
    elif style == 1:    # full range with about 10% forced to the extremes
        a = rng.integers(INT8_MIN, INT8_MAX + 1, size=shape)
        extreme = rng.choice([INT8_MIN, INT8_MAX], size=shape)
        a = np.where(rng.random(shape) < 0.10, extreme, a)
    elif style == 2:    # sparse: mostly zeros
        a = rng.integers(INT8_MIN, INT8_MAX + 1, size=shape)
        a = np.where(rng.random(shape) < 0.85, 0, a)
    else:               # small magnitudes, like most real quantized weights
        a = rng.integers(-8, 9, size=shape)
    return a.astype(np.int8)


def divisors(k: int) -> list[int]:
    return [d for d in range(1, k + 1) if k % d == 0]


def build_cases(cw: CaseWriter, rng: np.random.Generator, n_random: int) -> None:
    lanes, max_n = cw.lanes, cw.lanes * cw.max_col_words

    # ---- 1. Real model shapes (n = dim, GS as llama2.c's export.py picks it) ----
    # stories15M: dim 288 -> GS 32.  stories110M: dim 768 -> GS 64 (GS 32 also tested).
    # TinyLlama: dim 2048 -> GS 64.  A few dozen rows each.
    for n, GS, d in [(288, 32, 32), (768, 32, 24), (768, 64, 24), (2048, 64, 24)]:
        W = random_int8(rng, (d, n), style=0)
        x = random_int8(rng, (n,), style=0)
        cw.add(f"real_n{n}_gs{GS}", CAT_REAL, W, x, GS)

    # ---- 2. Extremes at the widest supported row, one group per row ----
    # These are the only cases that reach the top bits of the adder tree and
    # the accumulator. Random data essentially never does.
    d = 3
    for name, w_val, x_val in [("extreme_neg128_x_neg128", -128, -128),
                               ("extreme_pos127_x_neg127", 127, -127)]:
        W = np.full((d, max_n), w_val, dtype=np.int8)
        x = np.full((max_n,), x_val, dtype=np.int8)
        y = cw.add(name, CAT_EXTREME, W, x, GS=max_n)
        assert (y == max_n * w_val * x_val).all()

    # ---- 3. Identity matrix with x = 1, 2, 3, ... ----
    # Result (row, group) is x[row] if column `row` falls in that group, else 0.
    # A swapped lane or an off-by-one x address shows up as a readable pattern.
    for n, GS in [(64, 64), (96, 32)]:
        W = np.eye(n, dtype=np.int8)
        x = np.arange(1, n + 1, dtype=np.int8)
        y = cw.add(f"identity_n{n}_gs{GS}", CAT_IDENTITY, W, x, GS)
        expected = np.zeros((n, n // GS), dtype=np.int64)
        expected[np.arange(n), np.arange(n) // GS] = np.arange(1, n + 1)
        assert (y == expected).all()

    # ---- 4. Edge shapes ----
    edge_shapes = [
        # name                      rows  row_beats  group_beats
        ("edge_one_row",              1,     6,         2),
        ("edge_one_group_per_row",    5,     7,         7),
        ("edge_one_beat_per_group",   5,     6,         1),
        ("edge_minimal_1x1x1",        1,     1,         1),
        ("edge_one_beat_rows",       40,     1,         1),   # 40 results back to back
        ("edge_one_wide_row",         1, cw.max_col_words, cw.max_col_words),
    ]
    for name, d, row_beats, group_beats in edge_shapes:
        n, GS = row_beats * lanes, group_beats * lanes
        W = random_int8(rng, (d, n), style=1)
        x = random_int8(rng, (n,), style=1)
        cw.add(name, CAT_EDGE, W, x, GS)

    # ---- 5. Random shapes with random data ----
    for i in range(n_random):
        pick = rng.random()
        if pick < 0.70:
            row_beats = int(rng.integers(1, 25))
        elif pick < 0.90:
            row_beats = int(rng.integers(25, 97))
        else:
            row_beats = int(rng.integers(97, cw.max_col_words + 1))
        group_beats = int(rng.choice(divisors(row_beats)))
        d = int(rng.integers(1, 21))
        d = min(d, max(1, 4096 // row_beats))     # keep simulation time bounded
        n, GS = row_beats * lanes, group_beats * lanes
        W = random_int8(rng, (d, n), style=int(rng.integers(0, 4)))
        x = random_int8(rng, (n,), style=int(rng.integers(0, 4)))
        cw.add(f"random_{i:02d}", CAT_RANDOM, W, x, GS)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--seed", type=int, default=1, help="RNG seed (default 1)")
    ap.add_argument("--lanes", type=int, default=16, help="int8 elements per beat (default 16)")
    ap.add_argument("--max-col-words", type=int, default=512, help="x RAM depth in beats (default 512)")
    ap.add_argument("--random-cases", type=int, default=48, help="number of random shapes (default 48)")
    ap.add_argument("--out", type=Path, default=None, help="output directory (default vectors/lanes<LANES>)")
    args = ap.parse_args()

    if args.random_cases < 40:
        ap.error("--random-cases must be at least 40")
    for n, GS in [(288, 32), (768, 32), (768, 64), (2048, 64), (64, 64), (96, 32)]:
        if n % args.lanes or GS % args.lanes:
            ap.error(f"--lanes {args.lanes} does not divide the fixed shape n={n}, GS={GS}")

    out_dir = args.out or Path(__file__).resolve().parent / "vectors" / f"lanes{args.lanes}"
    out_dir.mkdir(parents=True, exist_ok=True)
    for stale in out_dir.glob("*.hex"):      # don't leave files from an older case list
        stale.unlink()

    cw = CaseWriter(out_dir, args.lanes, args.max_col_words)
    build_cases(cw, np.random.default_rng(args.seed), args.random_cases)
    cw.finish()

    names = ["real", "extreme", "identity", "edge", "random"]
    per_cat = ", ".join(f"{n}={c}" for n, c in zip(names, cw.outputs_per_category))
    print(f"gen_vectors: LANES={args.lanes} seed={args.seed}: {len(cw.manifest)} cases, "
          f"{sum(cw.outputs_per_category)} golden int32 outputs ({per_cat}) -> {out_dir}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
