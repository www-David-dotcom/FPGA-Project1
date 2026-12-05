set root [file dirname [file dirname [file normalize [info script]]]]
create_project io_sim [file join $root build io_sim] -part xc7z035ffg676-2 -force
add_files [list [file join $root src axi_io_bridge.v] [file join $root examples io_demo_ram.v]]
add_files -fileset sim_1 [file join $root tests tb_axi_io_bridge.sv]
set_property top tb_axi_io_bridge [get_filesets sim_1]
set_property xsim.simulate.runtime 0ns [get_filesets sim_1]
launch_simulation
run all
set passed [get_value -radix unsigned /tb_axi_io_bridge/test_passed]
close_sim
if {$passed != 1} { error "IO simulation failed; inspect the XSim transcript" }
puts "IO_RTL_TESTS_PASS"
