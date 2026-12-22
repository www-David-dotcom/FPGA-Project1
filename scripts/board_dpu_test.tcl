set root [file dirname [file dirname [file normalize [info script]]]]
source [file join $root scripts jtag_io.tcl]
source [file join $root scripts dpu_io.tcl]
if {$argc != 3} {
    error "Usage: vivado -mode batch -source scripts\\board_dpu_test.tcl -tclargs DATA_DIR JTAG_SERIAL --program-volatile-dpu"
}
if {[lindex $argv 2] ne "--program-volatile-dpu"} {
    error "Explicit --program-volatile-dpu acknowledgement is required"
}
set data_dir [file normalize [lindex $argv 0]]
set serial [lindex $argv 1]
set bitstream [file join $root build dpu_top dpu_top.runs impl_1 ax7350_dpu_top.bit]
set output_dir [file join $root build board_dpu_readback]
file mkdir $output_dir

set axi [dpu_io::open_hardware $serial $bitstream]
set code [catch {
    set failed {}
    for {set img 1} {$img <= 8} {incr img} {
        set input_path [file join $data_dir im$img conv1.input.dat]
        set expect_path [file join $data_dir im$img fc.output.dat]
        set expected [dpu_io::read_binary $expect_path 10]

        dpu_io::load_input $axi $input_path
        set start [clock milliseconds]
        dpu_io::start_inference $axi
        set st [dpu_io::wait_inference $axi 5000]
        set elapsed [expr {[clock milliseconds] - $start}]

        set actual [dpu_io::read_output_bytes $axi]
        dpu_io::write_binary [file join $output_dir "im$img.fc.output.dat"] $actual
        if {[catch {dpu_io::compare_bytes $actual $expected "im$img fc.output"} message]} {
            lappend failed $img
            puts "im$img: FAIL ($message) elapsed=${elapsed}ms"
        } else {
            puts "im$img: PASS elapsed=${elapsed}ms"
        }
    }
    if {[llength $failed] != 0} {
        error "DPU_BOARD_FAIL: wrong results for image(s) $failed"
    }
    puts "DPU_BOARD_PASS: all 8 images matched fc.output.dat (10 bytes each)"
} message options]
dpu_io::close_hardware
if {$code} { return -options $options $message }
