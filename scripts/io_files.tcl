namespace eval dpu_io {
    variable weights {
        {conv1 800} {conv2 18432} {conv3 36864} {conv4 73728} {fc 1280}
    }
    variable tensors {
        {conv1.input 1024} {conv1.output 32768}
        {conv2.input 8192} {conv2.output 16384}
        {conv3.input 16384} {conv3.output 4096}
        {conv4.input 4096} {conv4.output 2048}
        {fc.input 128} {fc.output 10}
    }
}

proc dpu_io::read_binary {path {expected_size -1}} {
    if {$expected_size >= 0 && [file size $path] != $expected_size} {
        error "$path: expected $expected_size bytes, got [file size $path]"
    }
    set channel [open $path rb]
    set bytes [read $channel]
    close $channel
    return $bytes
}

proc dpu_io::write_binary {path bytes} {
    set channel [open $path wb]
    puts -nonewline $channel $bytes
    close $channel
}

proc dpu_io::check_int8 {bytes name} {
    set offset [string first [binary format H2 80] $bytes]
    if {$offset >= 0} {
        error "$name: byte $offset is -128; assignment data must be in -127..127"
    }
}

proc dpu_io::write_mem {path bytes} {
    binary scan $bytes c* values
    set text ""
    foreach value $values { append text [format "%02x\n" [expr {$value & 255}]] }
    set channel [open $path w]
    fconfigure $channel -translation lf -encoding ascii
    puts -nonewline $channel $text
    close $channel
}

proc dpu_io::bytes_to_words {bytes} {
    set padding [expr {(4 - [string length $bytes] % 4) % 4}]
    append bytes [binary format "x$padding"]
    binary scan $bytes H* hex
    set words {}
    for {set i 0} {$i < [string length $hex]} {incr i 8} {
        set word ""
        foreach offset {6 4 2 0} {
            append word [string range $hex [expr {$i + $offset}] [expr {$i + $offset + 1}]]
        }
        lappend words $word
    }
    return $words
}

proc dpu_io::words_to_bytes {words length} {
    if {![string is integer -strict $length] || $length < 0 ||
        [llength $words] != ($length + 3) / 4} {
        error "Word count does not match requested byte length: $length"
    }
    set hex ""
    foreach word $words {
        if {![regexp {^[0-9a-fA-F]{8}$} $word]} { error "Invalid 32-bit hex word: $word" }
        foreach offset {6 4 2 0} {
            append hex [string range $word $offset [expr {$offset + 1}]]
        }
    }
    if {$length == 0} { return "" }
    return [string range [binary format H* $hex] 0 [expr {$length - 1}]]
}

proc dpu_io::dataset_files {data_dir} {
    variable weights
    variable tensors
    set files {}
    foreach item $weights {
        lassign $item name size
        lappend files [list [file join parameters "$name.dat"] $size]
    }
    for {set image 1} {$image <= 8} {incr image} {
        foreach item $tensors {
            lassign $item name size
            lappend files [list [file join "im$image" "$name.dat"] $size]
        }
    }
    return $files
}

proc dpu_io::prepare_data {data_dir output_dir} {
    variable weights
    set contents {}
    foreach item [dataset_files $data_dir] {
        lassign $item relative size
        set bytes [read_binary [file join $data_dir $relative] $size]
        check_int8 $bytes $relative
        dict set contents $relative $bytes
    }
    file mkdir $output_dir
    dict for {relative bytes} $contents {
        set path [file join $output_dir "[file rootname $relative].mem"]
        file mkdir [file dirname $path]
        write_mem $path $bytes
    }
    set packed ""
    foreach item $weights {
        lassign $item name size
        append packed [dict get $contents [file join parameters "$name.dat"]]
    }
    write_binary [file join $output_dir weights.bin] $packed
    write_mem [file join $output_dir weights.mem] $packed
    puts "Prepared [dict size $contents] tensors; weights.bin = [string length $packed] bytes"
}

proc dpu_io::compare_bytes {actual expected label} {
    if {[string length $actual] != [string length $expected]} {
        error "$label: byte count mismatch: [string length $actual] vs [string length $expected]"
    }
    if {$actual ne $expected} {
        binary scan $actual c* actual_values
        binary scan $expected c* expected_values
        for {set i 0} {$i < [llength $actual_values]} {incr i} {
            if {[lindex $actual_values $i] != [lindex $expected_values $i]} {
                error "$label: mismatch at byte $i: [lindex $actual_values $i] vs [lindex $expected_values $i]"
            }
        }
    }
}
