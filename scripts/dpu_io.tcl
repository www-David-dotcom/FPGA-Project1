# Host-side helpers for the DPU board integration.
# Source after scripts/jtag_io.tcl.

namespace eval dpu_io {
    variable input_base  0x00000000
    variable input_size  1024
    variable output_base 0x00010000
    variable output_size 10
    variable ctrl_addr   0x00020000
}

# Read the DPU control/status register.
proc dpu_io::status_word {axi} {
    return [dpu_io::read_word $axi 0x00020000]
}

proc dpu_io::status {axi} {
    set word [dpu_io::status_word $axi]
    if {[scan $word %x value] != 1} {
        error "Invalid DPU status word: $word"
    }
    return [dict create \
        raw $word \
        busy [expr {$value & 1}] \
        done [expr {($value >> 1) & 1}] \
        layer [expr {($value >> 2) & 7}] \
        act_error [expr {($value >> 5) & 1}] \
        wgt_error [expr {($value >> 6) & 1}]]
}

# Upload one 32x32 input image into activation buffer B and verify it.
proc dpu_io::load_input {axi path} {
    variable input_base
    variable input_size
    dpu_io::write_file $axi $input_base $path $input_size
}

# Start one full-network inference (conv1 -> ... -> fc).
proc dpu_io::start_inference {axi} {
    dpu_io::write_word $axi 0x00020000 00000001
}

# Poll until done. Returns the final status dictionary.
proc dpu_io::wait_inference {axi {timeout_ms 5000}} {
    set start [clock milliseconds]
    while 1 {
        set st [dpu_io::status $axi]
        if {[dict get $st act_error] || [dict get $st wgt_error]} {
            error "DPU hardware error while running: status=[dict get $st raw] act_error=[dict get $st act_error] wgt_error=[dict get $st wgt_error]"
        }
        if {[dict get $st done]} {
            return $st
        }
        if {[clock milliseconds] - $start > $timeout_ms} {
            error "Timed out after ${timeout_ms} ms waiting for DPU done; status=[dict get $st raw]"
        }
        after 1
    }
}

# Read the 10 FC output bytes from activation buffer A.
proc dpu_io::read_output {axi path} {
    variable output_base
    variable output_size
    dpu_io::read_file $axi $output_base $output_size $path
}

proc dpu_io::read_output_bytes {axi} {
    variable output_base
    variable output_size
    return [dpu_io::read_bytes $axi $output_base $output_size]
}
