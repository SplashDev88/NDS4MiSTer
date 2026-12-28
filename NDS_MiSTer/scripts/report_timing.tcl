# SPDX-License-Identifier: GPL-3.0-or-later
# Run quartus_sta -t scripts/report_timing.tcl in a fitted project.
# SDRAM checks adapted from GuardianSoul tools/fit/sdram_io_sta.tcl.
package require ::quartus::project
package require ::quartus::sta
project_open GuardianDS
create_timing_netlist
read_sdc
update_timing_netlist
set directory build/paths
file mkdir $directory
set out [open $directory/summary.txt w]
set pins [get_ports {SDRAM_DQ[*]}]
set capt [get_registers {*|nds_sdram_mc:mc|dq_in[*]}]
set early [get_clocks {emu|pll|pll_inst|altera_pll_i|general[3].gpll~PLL_OUTPUT_COUNTER|divclk}]
set main [get_clocks {emu|pll|pll_inst|altera_pll_i|general[0].gpll~PLL_OUTPUT_COUNTER|divclk}]
if {[get_collection_size $capt] != 16 || [get_collection_size $pins] != 16 ||
    [get_collection_size $early] != 1 || [get_collection_size $main] != 1 ||
    [get_collection_size [get_clocks sdram_clk_out]] != 1} {
    error "Check GuardianDS clock and pin assignments"
}
report_clocks -file $directory/clocks.txt
set corner 0
foreach_in_collection oc [get_available_operating_conditions] {
    incr corner
    set_operating_conditions $oc
    update_timing_netlist
    foreach kind {setup hold} {
        foreach {name options} [list \
                global [list -npaths 40 -nworst 1] \
                read [list -from $pins -to $capt -npaths 16 -nworst 1] \
                write [list -to_clock sdram_clk_out -npaths 80 -nworst 2] \
                itag [list -from_clock $early -to_clock $main -npaths 10 -nworst 1] \
                itag_in [list -from_clock $main -to_clock $early -npaths 10 -nworst 1]] {
            set result [eval report_timing -$kind $options -detail full_path -file $directory/$corner-$name-$kind.txt]
            puts $out [format "%d %-11s %-6s slack %s ns (%s paths)" $corner $name $kind [lindex $result 1] [lindex $result 0]]
        }
    }
    foreach kind {recovery removal} {
        set result [report_timing -$kind -npaths 10 -nworst 1 -detail full_path -file $directory/$corner-global-$kind.txt]
        puts $out [format "%d global %s slack %s ns (%s paths)" $corner $kind [lindex $result 1] [lindex $result 0]]
    }
    flush $out
}
close $out
delete_timing_netlist
project_close
