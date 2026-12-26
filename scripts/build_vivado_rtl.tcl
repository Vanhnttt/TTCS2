set root_dir "D:/Tailieuhoc/TTCS2"
set proj_dir "$root_dir/vivado_proj"
set proj_name "TTCS2_RTL"

file delete -force $proj_dir
create_project $proj_name $proj_dir -part xc7a35ticsg324-1L -force

add_files -norecurse [list \
    "$root_dir/rtl/clk_rst_gen.v" \
    "$root_dir/rtl/nco_sine_gen.v" \
    "$root_dir/rtl/fft_1024_rtl.v" \
    "$root_dir/rtl/img_stream_gen.v" \
    "$root_dir/rtl/eth_crc32.v" \
    "$root_dir/rtl/eth_udp_mii_tx.v" \
    "$root_dir/rtl/top_fft_eth_rtl.v" \
    "$root_dir/rtl/fft_twiddle_rom.mem" \
    "$root_dir/rtl/img_logo_kma.mem" \
]

add_files -fileset constrs_1 -norecurse "$root_dir/constraints/arty_a7_35t_rtl.xdc"

add_files -fileset sim_1 -norecurse [list \
    "$root_dir/sim/tb_top_system.sv" \
]
set_property top tb_top_system [get_filesets sim_1]
set_property -name {xsim.simulate.runtime} -value {all} -objects [get_filesets sim_1]

set_property top top_fft_eth_rtl [current_fileset]
update_compile_order -fileset sources_1
update_compile_order -fileset sim_1

puts "=== [1/3] Running Synthesis ==="
launch_runs synth_1 -jobs 8
wait_on_run synth_1
if {[get_property PROGRESS [get_runs synth_1]] != "100%"} {
    error "Synthesis failed!"
}

puts "=== [2/3] Running Implementation & Bitstream ==="
launch_runs impl_1 -to_step write_bitstream -jobs 8
wait_on_run impl_1
if {[get_property PROGRESS [get_runs impl_1]] != "100%"} {
    error "Implementation / Bitstream failed!"
}

puts "=== [3/3] Exporting Reports & Bitstream ==="
open_run impl_1
file mkdir "$root_dir/reports"
report_utilization -hierarchical -file "$root_dir/reports/utilization_rtl.rpt"
report_timing_summary -file "$root_dir/reports/timing_rtl.rpt"
report_power -file "$root_dir/reports/power_rtl.rpt"

set bit_src "$proj_dir/${proj_name}.runs/impl_1/top_fft_eth_rtl.bit"
file copy -force $bit_src "$root_dir/top_fft_eth_rtl.bit"
puts "=== BUILD COMPLETE: $root_dir/top_fft_eth_rtl.bit ==="
close_project
exit
