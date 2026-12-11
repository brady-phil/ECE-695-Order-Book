# Board test of the orderbook accelerator over AXI4-Lite, run from xsct. 
#
# Usage:
#   xsct ob_board_check.tcl <design.bit>   program the bitstream first
#   xsct ob_board_check.tcl                the bitstream is already programmed

set OB_BASE 0x44A00000
set errors 0

proc wr {off value} {
    global OB_BASE
    mwr [expr {$OB_BASE + $off}] $value
}

proc rd {off} { 
    global OB_BASE
    return [expr {[lindex [mrd -value [expr {$OB_BASE + $off}]] 0] & 0xFFFFFFFF}]
}

proc check {name got expected} {
    global errors
    if {$got != $expected} {
        incr errors
        puts [format "  FAIL %-22s got 0x%08X expected 0x%08X" $name $got $expected]
    } else {
        puts [format "  ok   %-22s 0x%08X" $name $got]
    } 
}

# one message
proc send {name words} {
    puts "send: $name"
    foreach word [lrange $words 0 end-1] {
        wr 0x08 $word
    }
    wr 0x0C [lindex $words end]
}

connect
if {[llength $argv] >= 1} {
    targets -set -nocase -filter {name =~ "xc7s*"}
    fpga -file [lindex $argv 0]
    after 1000
}
targets -set -nocase -filter {name =~ "*microblaze*#0*"}
catch {stop}

# setup (soft reset, window bases at tick 68632, stock 0 = locate 1, enable)
wr 0x00 0x2
foreach stock {0 1} {
    wr 0x20 $stock
    wr 0x24 68632
}
wr 0x18 [expr {(0 << 16) | 1}]
wr 0x1C 0x1
wr 0x00 0x1
check "CTRL" [rd 0x00] 0x1

# messages 
send "add bid 100 @ 691.44" {0x00010041 0xCE1A1F00 0x0000F0D9 0x00000000 0x42011000 0x64000000 0x20565649 0x20202020 0x60816900}
send "add bid 50 @ 691.45" {0x00010041 0xCE1A1F00 0x0000F0D9 0x00000000 0x42021000 0x32000000 0x20565649 0x20202020 0xC4816900}
send "delete the 691.45 order" {0x00010044 0x0A1B1F00 0x0000BA74 0x00000000 0x00021000}
send "add, unmapped locate 2" {0x00020041 0xCE1A1F00 0x0000F0D9 0x00000000 0x53012000 0x0A000000 0x20565649 0x20202020 0x28826900}
send "cancel 40 of 691.44" {0x00010058 0x461B1F00 0x0000840F 0x00000000 0x00011000 0x00280000}
after 10

# records: { {type flags tick} {stock side} {shares at best} {seq} }
set expected {
    {0x11010E18 0x00000000 100 0}
    {0x11010E19 0x00000000 50 1}
    {0x11010E18 0x00000000 100 2}
    {0x10010E18 0x00000000 60 4}
}
check "OUT_STATUS" [rd 0x10] [llength $expected]
set rec_idx 0
foreach rec $expected {
    set word_idx 0
    foreach word $rec {
        check "record $rec_idx word $word_idx" [rd 0x14] $word
        incr word_idx
    }
    incr rec_idx
}

# counters and status
check "OUT_STATUS (empty)" [rd 0x10] 0
check "STATUS" [rd 0x04] 0
check "CNT_MSGS" [rd 0x28] 5
check "CNT_UPDATES" [rd 0x2C] 4
check "CNT_EVENTS" [rd 0x30] 4
check "CNT_HANDBACK" [rd 0x34] 0

if {$errors == 0} {
    puts "PASS"
} else {
    puts "FAIL: $errors errors"
}
