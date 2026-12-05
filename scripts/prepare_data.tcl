source [file join [file dirname [info script]] io_files.tcl]
if {$argc != 2} {
    error "Usage: vivado -mode batch -source scripts\\prepare_data.tcl -tclargs DATA_DIR OUTPUT_DIR"
}
dpu_io::prepare_data [file normalize [lindex $argv 0]] [file normalize [lindex $argv 1]]
