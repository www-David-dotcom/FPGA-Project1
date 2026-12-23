source [file join [file dirname [info script]] io_files.tcl]
namespace eval dpu_io { variable transaction_id 0 }

proc dpu_io::open_hardware {serial {bitstream ""}} {
    open_hw
    if {[llength [get_hw_servers -quiet]] == 0} {
        connect_hw_server -url localhost:3121
    }
    catch {close_hw_target -quiet}
    set matching {}
    foreach target [get_hw_targets] {
        if {[lindex [split $target /] end] eq $serial} { lappend matching $target }
    }
    if {[llength $matching] != 1} {
        error "Expected exactly one JTAG target with serial $serial; got $matching"
    }
    current_hw_target [lindex $matching 0]
    open_hw_target
    set devices [get_hw_devices -filter {PART == xc7z035}]
    if {[llength $devices] != 1} { error "Expected one xc7z035 device; got $devices" }
    set device [lindex $devices 0]
    current_hw_device $device
    if {$bitstream ne ""} {
        if {![file isfile $bitstream]} { error "Missing bitstream: $bitstream" }
        set_property PROGRAM.FILE [file normalize $bitstream] $device
        program_hw_devices $device
    }
    refresh_hw_device $device
    set interfaces [get_hw_axis]
    if {[llength $interfaces] != 1} { error "Expected one JTAG AXI master; got $interfaces" }
    set axi [lindex $interfaces 0]
    reset_hw_axi $axi
    set status [string tolower [raw_transaction $axi READ 0xfffffffc]]
    if {$status ne "494f0100" && $status ne "494f0101"} { check_status $status }
    if {$status eq "494f0101"} { puts "Clearing a previously latched IO fault for this new session" }
    raw_transaction $axi WRITE 0xfffffffc 00000001
    check_status [raw_transaction $axi READ 0xfffffffc]
    return $axi
}

proc dpu_io::close_hardware {} {
    close_hw_target
    disconnect_hw_server
    close_hw
}

proc dpu_io::check_span {address length} {
    if {![string is wideinteger -strict $address] || $address < 0 ||
        $address > 0xffffffff || ($address & 3) != 0} {
        error "Base address must be a 32-bit, four-byte-aligned byte address: $address"
    }
    if {![string is integer -strict $length] || $length <= 0 ||
        $address + (($length + 3) / 4) * 4 > 0x100000000} {
        error "Invalid transfer length/address span: $length at $address"
    }
}

proc dpu_io::raw_transaction {axi type address {data ""}} {
    variable transaction_id
    check_span $address 4
    set name "dpu_io_[pid]_[incr transaction_id]"
    set arguments [list $name $axi -type $type -address [format %08x $address] -len 1]
    if {$type eq "WRITE"} {
        if {![regexp {^[0-9a-fA-F]{8}$} $data]} { error "Invalid 32-bit write data: $data" }
        lappend arguments -data $data
    }
    set transaction [create_hw_axi_txn {*}$arguments]
    set code [catch {
        run_hw_axi $transaction
        set result [get_property DATA $transaction]
    } message options]
    delete_hw_axi_txn $transaction
    if {$code} { return -options $options $message }
    return $result
}

proc dpu_io::check_status {status} {
    switch -- [string tolower $status] {
        494f0100 { return }
        494f0101 { error "IO bridge reports an AXI/backend fault; clear status only after investigating" }
        default { error "IO bridge identity/status mismatch: $status (expected 494f0100)" }
    }
}

proc dpu_io::word_transaction {axi type address {data ""}} {
    # Vivado 2017.4 JTAG transactions do not expose BRESP/RRESP as Tcl errors.
    set result [raw_transaction $axi $type $address $data]
    check_status [raw_transaction $axi READ 0xfffffffc]
    return $result
}

proc dpu_io::read_word {axi address} {
    return [word_transaction $axi READ $address]
}

proc dpu_io::write_word {axi address word} {
    word_transaction $axi WRITE $address $word
}

proc dpu_io::write_bytes {axi address bytes} {
    set length [string length $bytes]
    check_span $address $length
    if {$address + (($length + 3) / 4) * 4 > 0xfffffffc} {
        error "File transfer overlaps the reserved IO status register"
    }
    set words [bytes_to_words $bytes]
    set tail [expr {$length % 4}]
    if {$tail != 0} {
        # JTAG AXI writes full words; preserve bytes outside a short final word.
        set last_address [expr {$address + 4 * ([llength $words] - 1)}]
        set old [words_to_bytes [list [read_word $axi $last_address]] 4]
        set padded [words_to_bytes [list [lindex $words end]] 4]
        set merged "[string range $padded 0 [expr {$tail - 1}]][string range $old $tail 3]"
        lset words end [lindex [bytes_to_words $merged] 0]
    }
    foreach word $words {
        write_word $axi $address $word
        incr address 4
    }
}

proc dpu_io::read_bytes {axi address length} {
    check_span $address $length
    if {$address + (($length + 3) / 4) * 4 > 0xfffffffc} {
        error "File transfer overlaps the reserved IO status register"
    }
    set words {}
    for {set offset 0} {$offset < $length} {incr offset 4} {
        lappend words [read_word $axi [expr {$address + $offset}]]
    }
    return [words_to_bytes $words $length]
}

proc dpu_io::write_file {axi address path {expected_size -1}} {
    set bytes [read_binary $path $expected_size]
    write_bytes $axi $address $bytes
    compare_bytes [read_bytes $axi $address [string length $bytes]] $bytes $path
    puts "Verified upload: $path ([string length $bytes] bytes)"
}

proc dpu_io::read_file {axi address length path} {
    write_binary $path [read_bytes $axi $address $length]
    puts "Saved $length bytes to $path"
}
