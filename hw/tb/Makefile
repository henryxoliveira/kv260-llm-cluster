# Verilator simulation for the RTL in hw/rtl/.
#
#   make          generate vectors (NumPy), build, and run everything:
#                 the sdp_ram testbench, then the matvec_int8 regression at
#                 LANES=16 and LANES=8
#   make lint     Verilator -Wall on the RTL alone; any warning is an error
#   make trace    run one short matvec case and dump tb_matvec_int8.vcd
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
RAM_TOP    := tb_sdp_ram
RTL_RAM    := ../rtl/sdp_ram.sv
RTL_ENGINE := ../rtl/matvec_int8.sv
RTL        := $(RTL_RAM) $(RTL_ENGINE)
LANES_LIST := 16 8

VERILATOR ?= verilator
PYTHON    ?= python3
SEED      ?= 1

TRACE_CASE   ?= real_n288_gs32
TRACE_WSTALL ?= 0
TRACE_YSTALL ?= 0

# -Wall with no -Wno-fatal: a warning in the RTL or a testbench stops the build.
# --assert turns on the assertions inside the RTL.
# --timescale gives every module the same time unit, so no file needs its own.
VFLAGS    := --binary --timing --assert --trace -Wall --timescale 1ns/1ps -j 0
LINTFLAGS := --lint-only -Wall --timescale 1ns/1ps

.PHONY: all run vectors build lint trace clean run-sdp-ram
.SECONDARY:

all: run

vectors: $(foreach L,$(LANES_LIST),vectors/lanes$(L)/manifest.txt)
build:   obj_dir/sdp_ram/V$(RAM_TOP) $(foreach L,$(LANES_LIST),obj_dir/lanes$(L)/V$(TOP))
run:     run-sdp-ram $(foreach L,$(LANES_LIST),run-lanes$(L))

# ---- sdp_ram: small standalone testbench, no vectors needed ----
obj_dir/sdp_ram/V$(RAM_TOP): $(RTL_RAM) $(RAM_TOP).sv
	@mkdir -p obj_dir/sdp_ram
	$(VERILATOR) $(VFLAGS) --top-module $(RAM_TOP) --Mdir obj_dir/sdp_ram $(RTL_RAM) $(RAM_TOP).sv

run-sdp-ram: obj_dir/sdp_ram/V$(RAM_TOP)
	./obj_dir/sdp_ram/V$(RAM_TOP)

# ---- matvec_int8 ----
# Golden vectors. `$*` is the part matched by `%`, here the lane count.
vectors/lanes%/manifest.txt: gen_vectors.py
	$(PYTHON) gen_vectors.py --lanes $* --seed $(SEED) --out vectors/lanes$*

# One simulator binary per lane count (LANES is a parameter of the testbench).
obj_dir/lanes%/V$(TOP): $(RTL) $(TOP).sv
	@mkdir -p obj_dir/lanes$*
	$(VERILATOR) $(VFLAGS) --top-module $(TOP) -GLANES=$* --Mdir obj_dir/lanes$* $(RTL) $(TOP).sv

run-lanes%: obj_dir/lanes%/V$(TOP) vectors/lanes%/manifest.txt
	./obj_dir/lanes$*/V$(TOP) +vectors=vectors/lanes$*

# ---- lint: RTL only ----
# The engine at both lane counts, the view synthesis sees (assertions compiled
# out by SYNTHESIS), and the RAM by itself.
lint:
	$(VERILATOR) $(LINTFLAGS) --assert --top-module matvec_int8 $(RTL)
	$(VERILATOR) $(LINTFLAGS) --assert --top-module matvec_int8 -GLANES=8 $(RTL)
	$(VERILATOR) $(LINTFLAGS) --top-module matvec_int8 -DSYNTHESIS $(RTL)
	$(VERILATOR) $(LINTFLAGS) --top-module sdp_ram $(RTL_RAM)
	@echo "lint: clean"

trace: obj_dir/lanes16/V$(TOP) vectors/lanes16/manifest.txt
	./obj_dir/lanes16/V$(TOP) +vectors=vectors/lanes16 +trace \
	    +case=$(TRACE_CASE) +wstall=$(TRACE_WSTALL) +ystall=$(TRACE_YSTALL)
	@echo "wrote tb_matvec_int8.vcd"

clean:
	rm -rf obj_dir vectors *.vcd
