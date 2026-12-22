set root [file dirname [file dirname [file normalize [info script]]]]
set build [file join $root build dpu_top]
set synth_only [expr {[info exists argv] && [lsearch -exact $argv "--synth-only"] >= 0}]
create_project dpu_top $build -part xc7z035ffg676-2 -force
set_param general.maxThreads 4

set rtl_files [list \
    [file join $root src activation_buffer.v] \
    [file join $root src agu.v] \
    [file join $root src axi_io_bridge.v] \
    [file join $root src axi_io_dpu_backend.v] \
    [file join $root src ax7350_dpu_top.v] \
    [file join $root src dpu_controller.v] \
    [file join $root src dpu_top.v] \
    [file join $root src pe_array.v] \
    [file join $root src pe_mac.v] \
    [file join $root src pooling.v] \
    [file join $root src requantize.v] \
    [file join $root src result_writer.v] \
    [file join $root src weight_buffer.v] \
    [file join $root io dpu_io_adapter.v]]
add_files $rtl_files
add_files -fileset constrs_1 [file join $root constrs ax7350_dpu.xdc]

# Weight ROM initialization files ($readmemh in weight_buffer.v).
set mem_dir [file join $root mem]
set_property generic "MEM_DIR=\"[file normalize $mem_dir]\"" [get_filesets sources_1]

create_ip -name jtag_axi -vendor xilinx.com -library ip -version 1.2 -module_name jtag_axi_0
set_property CONFIG.PROTOCOL 2 [get_ips jtag_axi_0]
generate_target all [get_ips jtag_axi_0]
set_property top ax7350_dpu_top [current_fileset]

launch_runs synth_1 -jobs 4
wait_on_run synth_1
if {[get_property PROGRESS [get_runs synth_1]] ne "100%"} {
    error "Synthesis did not complete: [get_property STATUS [get_runs synth_1]]"
}
open_run synth_1
report_utilization -file [file join $build synth_utilization.rpt]
close_design
if {$synth_only} {
    puts "DPU_SYNTH_PASS"
    return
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
        error "DPU did not meet $delay_type timing"
    }
}
puts "DPU_BUILD_PASS: [file join $build dpu_top.runs impl_1 ax7350_dpu_top.bit]"
