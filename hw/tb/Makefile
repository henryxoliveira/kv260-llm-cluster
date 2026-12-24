# Verilator simulation for hw/rtl/matvec_int8.sv.
#
#   make          generate vectors (NumPy), build, and run the whole regression
#                 at LANES=16 and LANES=8
#   make lint     Verilator -Wall on the RTL alone; any warning is an error
#   make trace    run one short case and dump tb_matvec_int8.vcd
#                 (open with GTKWave or Surfer)
#   make clean
#
# Requires Verilator >= 5.0 (for --timing, which lets a plain SystemVerilog
# testbench use `#5` and `@(posedge clk)`) and Python 3 with NumPy.
#
# Useful overrides:
#   make SEED=7                         different random vectors
#   make trace TRACE_CASE=random_00 TRACE_WSTALL=0 TRACE_YSTALL=80

TOP        := tb_matvec_int8
RTL        := ../rtl/matvec_int8.sv
TB         := $(TOP).sv
LANES_LIST := 16 8

VERILATOR ?= verilator
PYTHON    ?= python3
SEED      ?= 1

TRACE_CASE   ?= real_n288_gs32
TRACE_WSTALL ?= 0
TRACE_YSTALL ?= 0

# -Wall with no -Wno-fatal: a warning in the RTL or the testbench stops the build.
# --assert turns on the assertions inside the RTL.
# --timescale gives every module the same time unit, so no file needs its own.
VFLAGS := --binary --timing --assert --trace -Wall --timescale 1ns/1ps \
          --top-module $(TOP) -j 0

.PHONY: all run vectors build lint trace clean
.SECONDARY:

all: run

vectors: $(foreach L,$(LANES_LIST),vectors/lanes$(L)/manifest.txt)
build:   $(foreach L,$(LANES_LIST),obj_dir/lanes$(L)/V$(TOP))
run:     $(foreach L,$(LANES_LIST),run-lanes$(L))

# Golden vectors. `$*` is the part matched by `%`, here the lane count.
vectors/lanes%/manifest.txt: gen_vectors.py
	$(PYTHON) gen_vectors.py --lanes $* --seed $(SEED) --out vectors/lanes$*

# One simulator binary per lane count (LANES is a parameter of the testbench).
obj_dir/lanes%/V$(TOP): $(RTL) $(TB)
	@mkdir -p obj_dir/lanes$*
	$(VERILATOR) $(VFLAGS) -GLANES=$* --Mdir obj_dir/lanes$* $(RTL) $(TB)

run-lanes%: obj_dir/lanes%/V$(TOP) vectors/lanes%/manifest.txt
	./obj_dir/lanes$*/V$(TOP) +vectors=vectors/lanes$*

# RTL only, at both lane counts, plus the view synthesis sees (assertions off).
lint:
	$(VERILATOR) --lint-only -Wall --assert --timescale 1ns/1ps --top-module matvec_int8 $(RTL)
	$(VERILATOR) --lint-only -Wall --assert --timescale 1ns/1ps --top-module matvec_int8 -GLANES=8 $(RTL)
	$(VERILATOR) --lint-only -Wall --timescale 1ns/1ps --top-module matvec_int8 -DSYNTHESIS $(RTL)
	@echo "lint: clean"

trace: obj_dir/lanes16/V$(TOP) vectors/lanes16/manifest.txt
	./obj_dir/lanes16/V$(TOP) +vectors=vectors/lanes16 +trace \
	    +case=$(TRACE_CASE) +wstall=$(TRACE_WSTALL) +ystall=$(TRACE_YSTALL)
	@echo "wrote tb_matvec_int8.vcd"

clean:
	rm -rf obj_dir vectors *.vcd
