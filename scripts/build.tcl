# ==============================================================================
# build.tcl -- Recreate Vivado project from scratch and build KC705 bitstream
#
# Usage:
#   vivado -mode batch -source scripts/build.tcl
#   vivado -mode batch -source scripts/build.tcl -tclargs proj   ;# project only
#   vivado -mode batch -source scripts/build.tcl -tclargs synth  ;# up to synth
#   vivado -mode batch -source scripts/build.tcl -tclargs bit    ;# full bitstream
# ==============================================================================

set script_dir [file dirname [file normalize [info script]]]
set root_dir   [file normalize [file join $script_dir ".."]]
set build_dir  [file join $root_dir "build"]
set proj_dir   [file join $build_dir "vivado_project"]
set proj_name  "read_sfp"
set part_name  "xc7k325tffg900-2"

set target_stage "bit"
if {$argc > 0} {
    set target_stage [lindex $argv 0]
}

file mkdir $build_dir

puts "INFO: Creating Vivado project '$proj_name' in $proj_dir for $part_name"
create_project -force $proj_name $proj_dir -part $part_name

# Add ONLY synthesizable RTL sources (never simulation models or stubs)
set rtl_files [list \
    [file join $root_dir "rtl" "uart_tx.v"] \
    [file join $root_dir "rtl" "i2c_master.v"] \
    [file join $root_dir "rtl" "sfp_ddm_reader.v"] \
    [file join $root_dir "rtl" "report_fmt.v"] \
    [file join $root_dir "rtl" "top.v"] \
]
add_files -norecurse -fileset sources_1 $rtl_files
set_property top top [current_fileset]

# Add constraints
set xdc_file [file join $root_dir "constr" "kc705_sfp.xdc"]
add_files -norecurse -fileset constrs_1 [list $xdc_file]

update_compile_order -fileset sources_1

if {$target_stage eq "proj"} {
    puts "INFO: Project created successfully (stopping before synthesis)."
    close_project
    return
}

# Run Synthesis
puts "INFO: Launching synthesis..."
launch_runs synth_1 -jobs 4
wait_on_run synth_1
if {[get_property PROGRESS [get_runs synth_1]] ne "100%"} {
    error "ERROR: Synthesis failed!"
}

open_run synth_1 -name synth_1
report_utilization -file [file join $build_dir "post_synth_util.rpt"]

if {$target_stage eq "synth"} {
    puts "INFO: Synthesis complete."
    close_project
    return
}

# Run Implementation & Bitstream
puts "INFO: Launching implementation and bitstream generation..."
launch_runs impl_1 -to_step write_bitstream -jobs 4
wait_on_run impl_1
if {[get_property PROGRESS [get_runs impl_1]] ne "100%"} {
    error "ERROR: Implementation/bitstream generation failed!"
}

open_run impl_1
report_timing_summary -file [file join $build_dir "post_route_timing.rpt"]
report_utilization    -file [file join $build_dir "post_route_util.rpt"]

set src_bit [file join $proj_dir "${proj_name}.runs" "impl_1" "top.bit"]
set dst_bit [file join $build_dir "top.bit"]
file copy -force $src_bit $dst_bit

puts "INFO: Build finished. Bitstream written to $dst_bit"
close_project
