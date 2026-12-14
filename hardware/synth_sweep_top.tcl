# Synthesizes the whole accelerator (order_book_top) alone for several table and window sizes.
set out_dir [file normalize "[file dirname [info script]]/../results/synth_sweep_top"]
file mkdir $out_dir

# sets, ways, window levels
set configs {
    {1024 8 1024}
    {1024 8 2048}
    {1024 8 4096}
    {1024 4 512}
    {1024 4 1024}
    {1024 4 2048}
    {1024 4 4096}
    {1024 4 8192}
    {512 8 8192}
}

set csv [open "$out_dir/summary.csv" w]
puts $csv "sets,ways,window,luts,ffs,bram_tiles,dsps,wns_ns"

foreach config $configs {
    lassign $config sets ways window
    set name "${sets}x${ways}_w${window}"

    synth_design -top order_book_top -mode out_of_context \
        -generic SETS=$sets -generic WAYS=$ways -generic W=$window
    create_clock -period 10.000 -name clk [get_ports clk]

    report_utilization -file "$out_dir/${name}_util.rpt"
    report_timing_summary -file "$out_dir/${name}_timing.rpt"

    set util [report_utilization -return_string]
    regexp {\| Slice LUTs\*?\s+\|\s+(\d+)} $util -> luts
    regexp {\| Slice Registers\s+\|\s+(\d+)} $util -> ffs
    regexp {\| Block RAM Tile\s+\|\s+([\d.]+)} $util -> bram
    regexp {\| DSPs\s+\|\s+(\d+)} $util -> dsps
    set wns [get_property SLACK [get_timing_paths -max_paths 1 -setup]]
    puts $csv "$sets,$ways,$window,$luts,$ffs,$bram,$dsps,$wns"
    flush $csv

    close_design
}

close $csv
puts "Done: $out_dir/summary.csv"
