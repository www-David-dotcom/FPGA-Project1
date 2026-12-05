set root [file dirname [file dirname [file normalize [info script]]]]
source [file join $root scripts jtag_io.tcl]
if {$argc != 3} {
    error "Usage: vivado -mode batch -source scripts\\board_io_test.tcl -tclargs DATA_DIR JTAG_SERIAL --program-volatile-demo"
}
if {[lindex $argv 2] ne "--program-volatile-demo"} {
    error "Explicit --program-volatile-demo acknowledgement is required"
}
set data_dir [file normalize [lindex $argv 0]]
set serial [lindex $argv 1]
set bitstream [file join $root build io_demo io_demo.runs impl_1 ax7350_io_top.bit]
set image [dpu_io::read_binary [file join $data_dir im1 conv1.input.dat] 1024]
set weights [dpu_io::read_binary [file join $data_dir parameters conv1.dat] 800]
set scores [dpu_io::read_binary [file join $data_dir im1 fc.output.dat] 10]
set axi [dpu_io::open_hardware $serial $bitstream]
set code [catch {
    set start [clock milliseconds]
    dpu_io::write_bytes $axi 0 $image
    dpu_io::compare_bytes [dpu_io::read_bytes $axi 0 1024] $image "Image round trip"
    dpu_io::write_bytes $axi 1024 $weights
    dpu_io::compare_bytes [dpu_io::read_bytes $axi 1024 800] $weights "Weight round trip"
    set sentinels [binary format H* a5a5a5a5a5a5a5a5a5a5a5a5]
    dpu_io::write_bytes $axi 2048 $sentinels
    dpu_io::write_bytes $axi 2048 $scores
    set actual [dpu_io::read_bytes $axi 2048 12]
    dpu_io::compare_bytes $actual "${scores}[binary format H* a5a5]" "10-byte tail preservation"
    set signed_pattern [binary format H* 00ff7f810a0d1a55]
    dpu_io::write_bytes $axi 4088 $signed_pattern
    dpu_io::compare_bytes [dpu_io::read_bytes $axi 4088 8] $signed_pattern "Signed/binary boundary pattern"
    set output_dir [file join $root build board_readback]
    file mkdir $output_dir
    dpu_io::write_binary [file join $output_dir im1.input.dat] [dpu_io::read_bytes $axi 0 1024]
    dpu_io::write_binary [file join $output_dir fc.reference.loopback.dat] [string range $actual 0 9]
    if {![catch {dpu_io::read_word $axi 4096} failure] ||
        ![string match "*AXI/backend fault*" $failure]} {
        error "Out-of-range AXI read did not surface the expected IO fault: $failure"
    }
    dpu_io::write_word $axi 0xfffffffc 00000001
    dpu_io::compare_bytes [dpu_io::read_bytes $axi 4088 8] $signed_pattern "Recovery after IO fault"
    puts "IO_BOARD_PASS: image=1024 weights=800 scores=10 bytes; elapsed=[expr {[clock milliseconds] - $start}]ms"
    puts "This is a transport loopback test, NOT DNN inference."
} message options]
dpu_io::close_hardware
if {$code} { return -options $options $message }
