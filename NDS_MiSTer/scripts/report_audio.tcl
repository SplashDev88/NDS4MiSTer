# SPDX-License-Identifier: GPL-3.0-or-later
# Run quartus_sta -t scripts/report_audio.tcl after fitting.
package require ::quartus::project
package require ::quartus::sta
project_open GuardianDS
create_timing_netlist
read_sdc
update_timing_netlist
file mkdir build/paths
set out [open build/paths/audio.txt w]
puts $out "Post-fit registers in the stereo crossings"
set regs [get_registers -nowarn {*|*audio|*}]
puts $out "Audio registers matched: [get_collection_size $regs]"
foreach stem {source_event_toggle event_meta event_sync event_settled event_seen source_pair_hold pair_meta pair_sync restart rate_pipe sync_req published stats_meta stats_sync} {
 set count 0
 foreach_in_collection reg $regs {
  set name [get_node_info -name $reg]
  if {[string match "*|$stem*" $name]} {incr count}
 }
 puts $out [format "%-24s %d" $stem $count]
}
if {[get_collection_size $regs] == 0} { error "No audio registers in fitted design" }
set corner 0
foreach_in_collection oc [get_available_operating_conditions] {
 incr corner
 set_operating_conditions $oc
 update_timing_netlist
 foreach kind {setup hold} {
  set r [report_timing -$kind -to $regs -npaths 5 -nworst 1 -detail full_path -file build/paths/$corner-audio-$kind.txt]
  puts $out [format "corner %d %-6s slack %s ns (%s paths to audio registers)" $corner $kind [lindex $r 1] [lindex $r 0]]
 }
}
close $out
delete_timing_netlist
project_close
