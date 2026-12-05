set root [file dirname [file dirname [file normalize [info script]]]]
source [file join $root scripts jtag_io.tcl]
if {$argc != 1} { error "Pass the assignment DATA_DIR using -tclargs" }
set data_dir [file normalize [lindex $argv 0]]
set output_dir [file join $root build file_tests]

proc expect_error {script} {
    if {![catch {uplevel 1 $script} message]} { error "Expected error: $script" }
}

set pattern [binary format H* 00ff7f810a0d1a55]
if {[dpu_io::bytes_to_words $pattern] ne {817fff00 551a0d0a}} {
    error "Little-endian word packing failed"
}
binary scan $pattern c* signed_values
if {$signed_values ne {0 -1 127 -127 10 13 26 85}} { error "Signed int8 decode failed" }
expect_error {dpu_io::check_int8 [binary format H* 80] invalid}
expect_error {dpu_io::words_to_bytes {123} 4}
expect_error {dpu_io::words_to_bytes {00000000} 5}
expect_error {dpu_io::check_span 1 4}
expect_error {dpu_io::check_span 0 0}
expect_error {dpu_io::check_span 0xfffffffc 5}
expect_error {dpu_io::read_binary [file join $data_dir im1 fc.output.dat] 11}

# Exercise the real transfer loops without requiring or touching a board.
rename dpu_io::read_word dpu_io::hardware_read_word
rename dpu_io::write_word dpu_io::hardware_write_word
namespace eval dpu_io { variable mock_memory {} }
proc dpu_io::read_word {axi address} {
    variable mock_memory
    if {![dict exists $mock_memory $address]} { error "Read of uninitialized mock word $address" }
    return [dict get $mock_memory $address]
}
proc dpu_io::write_word {axi address word} {
    variable mock_memory
    dict set mock_memory $address $word
}

for {set length 1} {$length <= 12} {incr length} {
    set bytes [string range [binary format H* 00ff7f810a0d1a55812233ff] 0 [expr {$length-1}]]
    set rounded [expr {(($length + 3) / 4) * 4}]
    dpu_io::write_bytes mock 0 [binary format H* [string repeat a5 $rounded]]
    dpu_io::write_bytes mock 0 $bytes
    set actual [dpu_io::read_bytes mock 0 $rounded]
    set expected "${bytes}[binary format H* [string repeat a5 [expr {$rounded-$length}]]]"
    dpu_io::compare_bytes $actual $expected "Length-$length transfer and tail"
}
expect_error {dpu_io::write_bytes mock 0 ""}
expect_error {dpu_io::write_bytes mock 0xfffffffc "abcd"}
expect_error {dpu_io::read_bytes mock 0xfffffffc 4}
expect_error {dpu_io::check_status 494f0101}
expect_error {dpu_io::check_status 00000000}
dpu_io::check_status 494f0100

dpu_io::prepare_data $data_dir $output_dir
set count 0
foreach item [dpu_io::dataset_files $data_dir] {
    lassign $item relative size
    set bytes [dpu_io::read_binary [file join $data_dir $relative] $size]
    set hex [dpu_io::read_binary [file join $output_dir "[file rootname $relative].mem"]]
    if {[string length $hex] != $size * 3 ||
        [regexp -all -line {^[0-9a-f]{2}$} $hex] != $size} {
        error "Malformed byte-per-line memory file for $relative"
    }
    set hex [string map [list "\n" ""] $hex]
    dpu_io::compare_bytes [binary format H* $hex] $bytes "$relative MEM conversion"
    set words [dpu_io::bytes_to_words $bytes]
    dpu_io::compare_bytes [dpu_io::words_to_bytes $words $size] $bytes "$relative word packing"
    incr count
}
set packed [dpu_io::read_binary [file join $output_dir weights.bin] 131104]
set offset 0
foreach item $dpu_io::weights {
    lassign $item name size
    set expected [dpu_io::read_binary [file join $data_dir parameters "$name.dat"] $size]
    dpu_io::compare_bytes [string range $packed $offset [expr {$offset+$size-1}]] $expected "$name packed offset"
    incr offset $size
}
puts "IO_FILE_TESTS_PASS: $count assignment files, packed weights, endian/signs, lengths 1..12, invalid input"
