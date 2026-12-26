set bit_file "D:/Tailieuhoc/TTCS2/top_fft_eth_rtl.bit"
if {![file exists $bit_file]} {
    error "Bitstream not found: $bit_file. Run BUILD_BITSTREAM.bat first."
}

open_hw_manager
connect_hw_server -allow_non_jtag
open_hw_target

set dev [lindex [get_hw_devices xc7a35t*] 0]
if {$dev eq ""} {
    error "No xc7a35t FPGA detected on JTAG!"
}
current_hw_device $dev
refresh_hw_device -update_hw_probes false $dev
set_property PROGRAM.FILE $bit_file $dev
program_hw_devices $dev

puts "=== PROGRAMMED PURE-RTL BITSTREAM TO ARTY A7-35T SUCCESSFULLY ==="
close_hw_target
disconnect_hw_server
close_hw_manager
exit
