set root [file dirname [file dirname [file normalize [info script]]]]
set build [file join $root build io_demo]
create_project io_demo $build -part xc7z035ffg676-2 -force
set_param general.maxThreads 4
add_files [list [file join $root src axi_io_bridge.v] \
    [file join $root examples io_demo_ram.v] \
    [file join $root examples ax7350_io_top.v]]
add_files -fileset constrs_1 [file join $root examples ax7350_io.xdc]
create_ip -name jtag_axi -vendor xilinx.com -library ip -version 1.2 -module_name jtag_axi_0
set_property CONFIG.PROTOCOL 2 [get_ips jtag_axi_0]
generate_target all [get_ips jtag_axi_0]
set_property top ax7350_io_top [current_fileset]
launch_runs synth_1 -jobs 4
wait_on_run synth_1
if {[get_property PROGRESS [get_runs synth_1]] ne "100%"} {
    error "Synthesis did not complete: [get_property STATUS [get_runs synth_1]]"
}
launch_runs impl_1 -to_step write_bitstream -jobs 4
wait_on_run impl_1
if {[get_property PROGRESS [get_runs impl_1]] ne "100%"} {
    error "Implementation did not complete: [get_property STATUS [get_runs impl_1]]"
}
open_run impl_1
report_timing_summary -file [file join $build timing_summary.rpt]
report_bus_skew -file [file join $build bus_skew.rpt]
report_utilization -file [file join $build utilization.rpt]
report_power -file [file join $build power.rpt]
foreach delay_type {max min} {
    set worst [get_timing_paths -delay_type $delay_type -max_paths 1]
    if {[llength $worst] == 0 || [get_property SLACK $worst] < 0} {
        error "IO demonstration did not meet $delay_type timing"
    }
}
puts "IO_BUILD_PASS: [file join $build io_demo.runs impl_1 ax7350_io_top.bit]"
