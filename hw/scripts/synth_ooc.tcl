# =============================================================================
# synth_ooc.tcl — out-of-context build of matvec_int8: synthesis, placement,
# routing, and the reports needed to judge it.
#
# Usage (from the repo root):
#   vivado -mode batch -source hw/scripts/synth_ooc.tcl                 ;# 5.000 ns = 200 MHz
#   vivado -mode batch -source hw/scripts/synth_ooc.tcl -tclargs 4.000  ;# 250 MHz
#
# Output, all under hw/build/ooc/ (ignored by git):
#   utilization.rpt     LUT / FF / BRAM / DSP counts
#   timing_summary.rpt  WNS, WHS and the constraint checks
#   worst_paths.rpt     the 10 worst setup paths, in full
#   drc.rpt             design rule checks (includes DSP pipelining warnings)
#   summary.txt         the one-line summary printed at the end
#
# What "out of context" means
#   The module is built alone, with no chip pins and no I/O buffers. That
#   answers one question quickly: can the logic INSIDE the engine meet timing?
#
# What this does NOT check
#   Paths that begin or end at a port (cfg_*, w_valid, w_data, y_ready, ...)
#   are untimed here, because nothing is on the other side of the port yet.
#   The WNS below covers register-to-register paths inside the module only.
#   The AXI wrapper will put registers on the other side and close those paths.
#
# Non-project mode: nothing is written to a .xpr project. The whole flow is
# the commands in this file, top to bottom, which is why it is easy to diff.
# =============================================================================

set script_dir [file dirname [file normalize [info script]]]
set hw_dir     [file normalize "$script_dir/.."]
set out_dir    "$hw_dir/build/ooc"
set top        "matvec_int8"
set fpga_part  "xck26-sfvc784-2LV-c"   ;# the K26 SOM on the KV260

# ---- Clock period: first script argument, default 5.000 ns ----
set clock_period_ns 5.000
if {[llength $argv] >= 1} {
    set clock_period_ns [lindex $argv 0]
}
if {![string is double -strict $clock_period_ns] || $clock_period_ns <= 0} {
    error "clock period must be a positive number of nanoseconds, got '$clock_period_ns'"
}
set clock_mhz [format "%.1f" [expr {1000.0 / $clock_period_ns}]]
puts "synth_ooc: $top on $fpga_part, clock period $clock_period_ns ns ($clock_mhz MHz)"

file mkdir $out_dir

# ---- The only constraint: the clock ----
# Written to a file and read BEFORE synth_design, because synthesis is
# timing-driven: it makes different choices when it knows the target period.
set xdc_path "$out_dir/ooc_clock.xdc"
set xdc_file [open $xdc_path w]
puts $xdc_file "create_clock -name clk -period $clock_period_ns \[get_ports clk\]"
close $xdc_file

# Every RTL file the top module needs, listed explicitly.
read_verilog -sv "$hw_dir/rtl/sdp_ram.sv"
read_verilog -sv "$hw_dir/rtl/matvec_int8.sv"
read_xdc $xdc_path

# ---- Synthesis ----
# -mode out_of_context : no I/O buffers on the ports.
# SYNTHESIS            : hides the simulation-only assertion block in the RTL.
synth_design -top $top -part $fpga_part -mode out_of_context -verilog_define SYNTHESIS

# ---- Implementation ----
opt_design
place_design
phys_opt_design
route_design

# ---- Reports ----
report_utilization    -file "$out_dir/utilization.rpt"
report_timing_summary -file "$out_dir/timing_summary.rpt" -delay_type min_max -max_paths 10
report_timing         -file "$out_dir/worst_paths.rpt" -setup -max_paths 10 -nworst 1 -sort_by slack
report_drc            -file "$out_dir/drc.rpt"

# ---- Numbers for the summary line ----
# LUTs and flip-flops are read from the utilization report text, so they are
# exactly what the report says. BRAM and DSP are counted as primitives.
proc utilization_value {report label} {
    if {[regexp -line "^\\|\\s*$label\\s*\\|\\s*(\\d+)" $report -> value]} {
        return $value
    }
    return "?"
}
set util_text [report_utilization -return_string]
set lut_count [utilization_value $util_text "CLB LUTs"]
set ff_count  [utilization_value $util_text "CLB Registers"]

set ramb36_cells [get_cells -quiet -hierarchical -filter {REF_NAME == RAMB36E2}]
set ramb18_cells [get_cells -quiet -hierarchical -filter {REF_NAME == RAMB18E2}]
set dsp_cells    [get_cells -quiet -hierarchical -filter {REF_NAME == DSP48E2}]
set bram_text    "[llength $ramb36_cells] RAMB36"
if {[llength $ramb18_cells] > 0} {
    append bram_text " + [llength $ramb18_cells] RAMB18"
}

set worst_setup_path [get_timing_paths -setup -max_paths 1 -nworst 1]
set worst_hold_path  [get_timing_paths -hold  -max_paths 1 -nworst 1]
set wns [get_property SLACK $worst_setup_path]
set whs [get_property SLACK $worst_hold_path]

# ---- Did the pipeline registers really go inside the DSPs? ----
# Each DSP48E2 has attributes saying how many of its internal registers are in
# use. Group the DSPs by that setting and print one line per distinct setting.
# The RTL is written so that every multiplier should have its A/B input
# register, its M register and its P register enabled.
array set dsp_register_configs {}
foreach dsp $dsp_cells {
    set config "AREG=[get_property AREG $dsp] BREG=[get_property BREG $dsp] MREG=[get_property MREG $dsp] PREG=[get_property PREG $dsp]"
    if {[info exists dsp_register_configs($config)]} {
        incr dsp_register_configs($config)
    } else {
        set dsp_register_configs($config) 1
    }
}
puts "synth_ooc: DSP internal register use:"
foreach config [lsort [array names dsp_register_configs]] {
    puts "synth_ooc:   $dsp_register_configs($config) x DSP48E2 with $config"
}

# DRC rules DPIP-* and DPOP-* are Vivado's warnings that a DSP input or output
# is not pipelined. Zero is the goal.
set drc_text [report_drc -return_string]
set dsp_pipeline_warnings [regexp -all -line {^(DPIP|DPOP)-\d+#\d+} $drc_text]
puts "synth_ooc: DSP pipelining DRC warnings (DPIP/DPOP): $dsp_pipeline_warnings"

# ---- The summary line ----
set timing_verdict [expr {$wns >= 0 ? "MET" : "NOT MET"}]
set summary "SUMMARY $top @ $clock_period_ns ns ($clock_mhz MHz): LUT=$lut_count FF=$ff_count BRAM=$bram_text DSP=[llength $dsp_cells] WNS=$wns ns WHS=$whs ns  timing $timing_verdict"
puts $summary

# Did the x RAM stay a block RAM? If not, Vivado says so with Synth 8-6849
# ("Infeasible attribute ram_style") in the log, and the RAMB36 count is 0.
if {[llength $ramb36_cells] == 0 && [llength $ramb18_cells] == 0} {
    puts "synth_ooc: WARNING: no block RAM was inferred; the x RAM is in LUTs. Check the log for Synth 8-6849."
}

set summary_file [open "$out_dir/summary.txt" w]
puts $summary_file $summary
close $summary_file

puts "synth_ooc: reports written to $out_dir"
