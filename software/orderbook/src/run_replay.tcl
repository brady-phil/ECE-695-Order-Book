# XSCT script for the bare-metal ITCH replay (mb_main.cpp).
#
# Load and run (the bitstream must already be programmed, e.g. by running the
# app once from Vitis, or pass it as the third argument):
#   xsct run_replay.tcl load <orderbook.elf> <itch.bin> [design.bit]
#
# Run another program on the image already in DDR3 (no 5-minute image download;
# the demo and mb_main.cpp use the same addresses):
#   xsct run_replay.tcl run <app.elf>
#
# After the UART prints "=== done ===", dump the best-price log:
#   xsct run_replay.tcl dump <bbo_log.bin>
#   python3 bbo_log_to_csv.py bbo_log.bin board_best_prices.csv
#
# Addresses must match mb_main.cpp.

set CTRL_ADDR  0x817F0000
set ITCH_BASE  0x81800000
set LOG_BASE   0x87800000
set ITCH_MAX   [expr {0x87800000 - 0x81800000}]
set CTRL_MAGIC 0x48435449
set LOG_MAGIC  0x314F4242

proc usage {} {
    puts "usage: xsct run_replay.tcl load <app.elf> <itch.bin> \[design.bit\]"
    puts "       xsct run_replay.tcl run <app.elf>"
    puts "       xsct run_replay.tcl dump <out_log.bin>"
    exit 1
}

proc select_microblaze {} {
    targets -set -nocase -filter {name =~ "*microblaze*#0*"}
}

if {[llength $argv] < 2} { usage }
set cmd [lindex $argv 0]

connect

if {$cmd eq "load"} {
    if {[llength $argv] < 3} { usage }
    set elf [lindex $argv 1]
    set bin [lindex $argv 2]
    set size [file size $bin]
    if {$size > $ITCH_MAX} {
        puts "ERROR: $bin is $size bytes; at most $ITCH_MAX fit below the log."
        exit 1
    }
    if {[llength $argv] >= 4} {
        targets -set -nocase -filter {name =~ "xc7s*"}
        fpga -file [lindex $argv 3]
        after 1000
    }
    select_microblaze
    rst -processor
    after 500
    puts "Downloading $elf"
    dow $elf
    puts "Downloading $bin ($size bytes) to [format 0x%08X $ITCH_BASE] (this takes a while over JTAG)"
    set t0 [clock seconds]
    dow -data $bin $ITCH_BASE
    puts "  done in [expr {[clock seconds] - $t0}] s"
    # Control block last, so a partially loaded image is never marked valid.
    mwr $CTRL_ADDR $CTRL_MAGIC
    mwr [expr {$CTRL_ADDR + 4}] $size
    puts "Starting. Watch the UART for results."
    con
} elseif {$cmd eq "run"} {
    set elf [lindex $argv 1]
    select_microblaze
    rst -processor
    after 500
    set ctrl [mrd -value $CTRL_ADDR 2]
    if {[lindex $ctrl 0] != $CTRL_MAGIC} {
        puts "ERROR: no image in DDR3 (control block magic [format 0x%08X [lindex $ctrl 0]]). Use load."
        exit 1
    }
    puts "Image already in DDR3: [lindex $ctrl 1] bytes"
    puts "Downloading $elf"
    dow $elf
    puts "Starting. Watch the UART for results."
    con
} elseif {$cmd eq "dump"} {
    set out [lindex $argv 1]
    select_microblaze
    catch {stop}
    set hdr [mrd -value $LOG_BASE 8]
    if {[lindex $hdr 0] != $LOG_MAGIC} {
        puts "ERROR: no log at [format 0x%08X $LOG_BASE] (magic [format 0x%08X [lindex $hdr 0]]). Did the run finish?"
        exit 1
    }
    set stored [lindex $hdr 3]
    set words [expr {8 + $stored * 6}]
    puts "Log: status=[lindex $hdr 1] count=[lindex $hdr 2] stored=$stored; reading $words words"
    mrd -bin -file $out $LOG_BASE $words
    puts "Wrote $out"
} else {
    usage
}
