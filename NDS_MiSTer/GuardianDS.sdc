# sys_top.sdc derives all four related clocks and their uncertainty.
# SDRAM CL3 with the inverted DDIO pin clock, OUT_REG=1 and RD_LAT=4.
# Assumptions from the GuardianSoul pin model. Recheck the speed grade,
# PCB delay and hold time for the module being tested.
set clk_sys {emu|pll|pll_inst|altera_pll_i|general[0].gpll~PLL_OUTPUT_COUNTER|divclk}
set clk_mem {emu|pll|pll_inst|altera_pll_i|general[1].gpll~PLL_OUTPUT_COUNTER|divclk}
set clk_2x  {emu|pll|pll_inst|altera_pll_i|general[2].gpll~PLL_OUTPUT_COUNTER|divclk}
set mem_pin [get_pins $clk_mem]
if {[get_collection_size $mem_pin] != 1} {
    post_message -type error "GuardianDS SDRAM reference clock not found"
}
create_generated_clock -name sdram_clk_out -source $mem_pin -divide_by 1 -invert [get_ports SDRAM_CLK]
set data_pins [get_ports {SDRAM_DQ[*]}]
set data_in [get_registers {*|nds_sdram_mc:mc|dq_in[*]}]
set pins [get_ports {SDRAM_A[*] SDRAM_BA[*] SDRAM_DQML SDRAM_DQMH SDRAM_DQ[*] SDRAM_nCS SDRAM_nRAS SDRAM_nCAS SDRAM_nWE}]
# CL3 read data captured 1.5 memory periods after beat launch.
set_input_delay -clock sdram_clk_out -max 6.5 $data_pins
set_input_delay -clock sdram_clk_out -min 2.5 $data_pins
set_multicycle_path -setup 2 -from $data_pins -to $data_in
set_output_delay -clock sdram_clk_out -max 2.5 $pins
set_output_delay -clock sdram_clk_out -min -1.5 $pins
# Held xport payload changes with the request toggle and is consumed
# only after synchronization and grant (GuardianSoul scripts/build_ds.sh).
set payload [get_registers {*|nds_sdram_xport:*|b_*}]
set mem_clk [get_clocks $clk_mem]
set_multicycle_path -setup 2 -from $payload -to $mem_clk
set_multicycle_path -hold 2 -from $payload -to $mem_clk

# Register enables in the unmodified DS timing domains. Adapted from
# GuardianSoul v0.6.0 scripts/build_ds.sh lines 481-542 and 575-633.
# Retain the short checks on phase selects and the first-cycle VRAM path.
# clk_2x = 2 x clk_sys, phase 0 (the double-pumped RAMs, docs/phase2-integration.md "Double-pumped RAMs";
# nds_lcache PUMP): what clk_sys logic launches for a pumped block is taken at the coincident clk_2x edge
# a whole clk_sys cycle later (port B's write registers, enabled only there, and the check's read
# address); the block's results go back through a clk_2x register (clk_2x -> clk_sys, half a cycle,
# timed as is). The one path that is really half a cycle, the clk_sys toggle into the phase register
# (tg -> ph), is one LUT, so the relaxed check keeps it well inside it (as arm_regfile PUMP, #788).
set_multicycle_path -setup -end 2 -from [get_clocks $clk_sys] -to [get_clocks $clk_2x]
# The ARM7 data tags' pump (nds_lcache WLATE 1) takes these at the middle edge: half a clock, not a whole one (constraints 2)
set lc_mid [get_registers -nowarn {*|nds_lcache:g_dtp.u_dtag|lw_* *|nds_lcache:g_dtp.u_dtag|g_pump.tg* *|nds_arm7_port:g_a7c.u_p7|ckd_a[*]*}]
if {[get_collection_size $lc_mid] > 0} {
  set_multicycle_path -setup -end 1 -from $lc_mid -to [get_clocks $clk_2x]
  set_multicycle_path -hold -end 0 -from $lc_mid -to [get_clocks $clk_2x]
  post_message -type info "ARM7 data tags' half-clock launches: [get_collection_size $lc_mid]"
}
set_multicycle_path -hold -end 1 -from [get_clocks $clk_sys] -to [get_clocks $clk_2x]
# PHN (gpu3d_gxrf phase_n, nds_lcache tn): a pump's phase is taken on clk_2x's first falling edge after the clk_sys edge, 3.7 ns later
set ph_n [get_registers -nowarn {*|gpu3d_gxrf:g_rf_pump.u_rf|phase_n* *|nds_lcache:*|g_pump.tn*}]
if {[get_collection_size $ph_n] > 0} {
  set_multicycle_path -setup -end 1 -from [get_clocks $clk_sys] -to $ph_n
  set_multicycle_path -hold -end 0 -from [get_clocks $clk_sys] -to $ph_n
}
post_message -type info "Pump phases by way of the falling edge: [get_collection_size $ph_n]"
# GX RF B alone holds the nominal read output through the intervening
# write. Those B-to-system paths get a full operand cycle. The buffered
# write and the phase toggle must meet the next 2x edge.
set gx_rf_phase [get_registers -nowarn {*|gpu3d_gxrf:g_rf_pump.u_rf|phase_q*}]
# GX_RF_W2: port A pumped too: its second write's registers (we2_q, wa2_q, wd2_q) launch the middle-edge write as
# port B's do, and port A's read output holds through it as port B's does
set gx_rf_mid [get_registers -nowarn {*|gpu3d_gxrf:g_rf_pump.u_rf|sys_phase* *|gpu3d_gxrf:g_rf_pump.u_rf|wa_q* *|gpu3d_gxrf:g_rf_pump.u_rf|wd_q* *|gpu3d_gxrf:g_rf_pump.u_rf|we_q* *|gpu3d_gxrf:g_rf_pump.u_rf|wa2_q* *|gpu3d_gxrf:g_rf_pump.u_rf|wd2_q* *|gpu3d_gxrf:g_rf_pump.u_rf|we2_q*}]
set gx_rf_b [get_registers -nowarn {*|gpu3d_gxrf:g_rf_pump.u_rf|*~portb_*}]
set gx_rf_a2 [get_registers -nowarn {*|gpu3d_gxrf:g_rf_pump.u_rf|*~porta_*}]
set gx_phase_n [get_collection_size $gx_rf_phase]
set gx_nmid [get_collection_size $gx_rf_mid]
set gx_nb [get_collection_size $gx_rf_b]
if {$gx_phase_n != 0 || $gx_nmid != 0 || $gx_nb != 0} {
  if {$gx_phase_n < 1 || $gx_nmid < 45 || $gx_nb < 7} {
    error "GX RF timing endpoints missing: $gx_phase_n phase, $gx_nmid half-cycle launch, $gx_nb B launch"
  }
  post_message -type info "GX RF paths: $gx_phase_n phase, $gx_nmid half-cycle launch, $gx_nb B launch"
  set_multicycle_path -setup -end 1 -from $gx_rf_mid -to [get_clocks $clk_2x]
  set_multicycle_path -hold -end 0 -from $gx_rf_mid -to [get_clocks $clk_2x]
  set_multicycle_path -setup -start 2 -from $gx_rf_b -to [get_clocks $clk_sys]
  set_multicycle_path -hold -start 1 -from $gx_rf_b -to [get_clocks $clk_sys]
  # GX_RF_W2: port A is clk_2x's only when the second write is built (its registers we2_q.. exist; without it port A is
  # clk_sys's and its paths keep their single cycle)
  set gx_rf_w2 [get_registers -nowarn {*|gpu3d_gxrf:g_rf_pump.u_rf|we2_q* *|gpu3d_gxrf:g_rf_pump.u_rf|wa2_q*}]
  if {[get_collection_size $gx_rf_w2] != 0 && [get_collection_size $gx_rf_a2] != 0} {
    set_multicycle_path -setup -start 2 -from $gx_rf_a2 -to [get_clocks $clk_sys]
    set_multicycle_path -hold -start 1 -from $gx_rf_a2 -to [get_clocks $clk_sys]
  }
  post_message -type info "GX RF second write: [get_collection_size $gx_rf_w2] registers, port A launch [get_collection_size $gx_rf_a2]"
}
# The lighting unit on clk_2x (gpu3d_gxlight2): its start is taken at the middle edge, half a clk_sys cycle after it is launched; what
# else clk_sys launches for it is steady for a whole cycle before it is read (the multicycle above)
set gx_lu2 [get_registers -nowarn {*|gpu3d_gxlight2:g_lu.u_light|start_q* *|gpu3d_gxlight3:g_lu.u_light|start_q* *|gpu3d_gxlight3:g_lu.u_light|start_k* *|gpu3d_gxlight3:g_lu.u_light|start_j* *|gpu3d_gxlight3:g_lu.u_light|start_l* *|gpu3d_gxlight3:g_lu.u_light|start_d*}]
if {[get_collection_size $gx_lu2] != 0} {
  set_multicycle_path -setup -end 1 -from $gx_lu2 -to [get_clocks $clk_2x]
  set_multicycle_path -hold -end 0 -from $gx_lu2 -to [get_clocks $clk_2x]
} elseif {[get_collection_size [get_registers -nowarn {*|gpu3d_gxlight2:g_lu.u_light|* *|gpu3d_gxlight3:g_lu.u_light|*}]] != 0} {
  error "GX lighting unit: its start register is missing"
}
post_message -type info "GX lighting unit on clk_2x: [get_collection_size $gx_lu2] start register(s)"
# arm7_ds: one ARM7 cycle is two clocks. E's registers change only at the end of ph 1, and every register below
# captures at the end of ph 1, two clocks after them. Not here: sho/shc, opc, the read and write numbers (ph 0),
# cpsr[11] (lands in ph 0), and what comes through the register file's read, whose ph 1 number changes in ph 0 (not in the list of launches).
# LAR's ldl (a load's last cycle: the adder passes sho alone) is one of them; its rla, kb and lsn go to sho, in ph 0.
set a7 "*g_a7ds.u_a7|"
set a7_from {}
foreach r {ins[*] k[*] tk[*] tpcal es[*] es.* e_mem e_blk e_mul e_mull e_swp e_sr e_rs0 b_usr ldl first mc rl[*] br[*] wcnt[*] cpsr[12] cpsr[10] cpsr[9] cpsr[8] cpsr[7] cpsr[6] cpsr[5] cpsr[4] cpsr[3] cpsr[2] cpsr[1] cpsr[0]} {
  lappend a7_from "$a7$r" "$a7$r~*"
}
set a7_to {}
foreach r {rf_wd[*] pc_f[*] addr[*] cpsr[*] es[*] es.* rl[*] br[*] wcnt[*] first mc z_en z_lo x e_v d_v} {
  lappend a7_to "$a7$r" "$a7$r~*"
}
set a7_fr [get_registers -nowarn $a7_from]
lappend a7_to "${a7}altdpram:rf_rtl_0|*"
set a7_tr [get_registers -nowarn $a7_to]
if {[get_collection_size $a7_fr] > 0} {
  set_multicycle_path -setup 2 -from $a7_fr -to $a7_tr
  set_multicycle_path -hold 1 -from $a7_fr -to $a7_tr
  post_message -type info "arm7_ds 2-clock paths: [get_collection_size $a7_fr] -> [get_collection_size $a7_tr]"
}
# The fabric's request: addr, be, wdata load on entering S_GO. An I/O register captures on S_GO's second clock (io_go2): 2 clocks.
# The VRAM (nds_vram res_q, va, st and the rest) has them only without DMA_VRP, when it is asked on S_WAIT. With DMA_VRP the
# request is up in S_GO's first clock (nds_fabric vrp_go, vrr_go), and nds_vram takes res_q, st, c_ack and r_q from addr, be, we
# and cpu at the end of that same clock: one clock, for all of them (fab_vr below, 1 only when core_top_ds.sv has DMA_VRP 0).
# NDSPlay082 (#4505, #4506) was fitted with two clocks and DMA_VRP 5: these paths were not checked there.
# A 2D fill's ack (nds_vram g_ack) needs g_req, which takes g_off out of the resolver: no path from addr.
# The cart's read register (nds_cart io_rdata) captures under rd = io_req (nds_io cart_req), S_GO's second clock, as the
# other I/O (RC11 #2443/#2444/#2436: fabric addr -> cart_reg -> io_rdata, cone -23 / -28 / -11 ns TNS at all three fits).
# The display's parameter RAM (nds_disp u_pr): its CPU writes (pr_io, ar_we) are all under wr = io_req && io_we, S_GO's
# second clock; its other writes (clears, the pending half pw_v) and its read address take nothing from the fabric
# (RC11 #2449 1asR: fabric addr -> u_pr porta we / datain -1.90 ns; nds_sdp_ram cone -25 ns TNS).
# The save states' register (nds_ss, 0x04000F1C): all it takes from the fabric is under io_req, so the same (#4413: fabric addr -> gxpage
# -0.989 ns, 8 endpoints, checked against one clock). Proof with planted bugs: sim/ds/fab2clk/run.sh
# nds_gpu3d's clear, fog and alpha registers (0x340-0x35F) are written under io_req alone, too (#4413: addr -> fog_color -0.272 ns, 7 endpoints)
# nds_l3d_xscroll's scroll register is written under io_req alone, too (#4422: addr -> xpos -0.310 ns, 7 endpoints). nds_disp_refs' memories
# are not here: their write ports are clocked on every clock (nds_disp PRQ takes the request out of them instead)
set fab "*|nds_fabric:u_fab|"
set fab_fr [get_registers -nowarn [list "${fab}addr\[*\]" "${fab}addr\[*\]~*" "${fab}be\[*\]" "${fab}be\[*\]~*" "${fab}wdata\[*\]" "${fab}wdata\[*\]~*" "${fab}we" "${fab}we~*" "${fab}cpu" "${fab}cpu~*"]]
set fab_to {}
set fab_vr 0
if {$fab_vr} { foreach u {res_q* va* vwe* vblk* vbe* vwd* st* vsv* c_ack* r_q*} { lappend fab_to "*|nds_vram:u_vram|$u" } }
post_message -type info "Fabric request into the VRAM unit: [expr {$fab_vr ? 2 : 1}] clock(s)"
foreach u {gpu2d:u_gpu2d|q_v* gpu2d:u_gpu2d|out_v* nds_cart:u_cart|io_rdata* nds_disp:u_disp|nds_sdp_ram:u_pr|* nds_io:*|* sys_*:*|* nds_sys:*|* nds_rtc*:*|* nds_spi*:*|* nds_ipc*:*|* nds_ss:u_ss|* nds_l3d_xscroll:g_3d.u_xscroll|xpos*
           nds_gpu3d:g_3d.u_gpu3d|fog_color* nds_gpu3d:g_3d.u_gpu3d|fog_offset* nds_gpu3d:g_3d.u_gpu3d|clear_attr1* nds_gpu3d:g_3d.u_gpu3d|clear_attr2* nds_gpu3d:g_3d.u_gpu3d|alpharef_val*} {
  lappend fab_to "*|$u"
}
set fab_tr [get_registers -nowarn $fab_to]
# nds_io disp_hit is used one clock after the address, not two (reviews-0831 constraints 1)
set fab_tr [remove_from_collection $fab_tr [get_registers -nowarn {*|nds_io:u_io|g_disp_early.disp_hit*}]]
# the memories read on every clock: their address registers take the address in the first of the two clocks as well
set fab_ck [get_registers -nowarn {*|sys_ipc:*|*address_reg* *|sys_math:*|*address_reg* *|sys_ram64be:u_regs|*porta_address_reg*}]
set fab_tr [remove_from_collection $fab_tr $fab_ck]
post_message -type info "Fabric request, one clock: [get_collection_size $fab_ck] memory address registers taken out of the two"
if {[get_collection_size $fab_fr] > 0 && [get_collection_size $fab_tr] > 0} {
  set_multicycle_path -setup 2 -from $fab_fr -to $fab_tr
  set_multicycle_path -hold 1 -from $fab_fr -to $fab_tr
  post_message -type info "Fabric request 2-clock paths: [get_collection_size $fab_fr] -> [get_collection_size $fab_tr]"
}

# Additional enable and phase constraints from the same release.
# The only early clock user is the ARM9 fetch tag RAM. The new tag
# is consumed one cycle after the first clk_sys edge. Keep hold checked
# against that first edge (1.55 ns after the early-clock launch).
set clk_sys_e {emu|pll|pll_inst|altera_pll_i|general[3].gpll~PLL_OUTPUT_COUNTER|divclk}
if {[get_collection_size [get_clocks $clk_sys_e]] != 1} {
    post_message -type error "ARM9 tag clock missing"
}
set_multicycle_path -setup 2 -from [get_clocks $clk_sys_e] -to [get_clocks $clk_sys]

# gpu3d_raster's P12 operand copies of the span descriptor (p12_ma = ad,
# p12_mc = abase << 17: the multiply-add lanes). sd_cur changes only when the
# walker loads a span, which waits until P0-P13 hold no pixel of the last one,
# and the new span's first pixel reaches P11 eleven or more advances later. So
# nothing P12 takes from sd_cur within two cycles of a change is used (a
# simulation check in gpu3d_raster asserts it: two unchanged cycles before
# any used capture). Setup on the second edge; hold against the edge before
# the launch, as for nds_psram_port: a capture at the edge sd_cur changes is
# never used either, P0-P13 being empty then (#480: -0.076 ns setup; #491/
# #492: -0.050 ns hold with -hold 1, the skew above the copy's delay).
set r3d {*|gpu3d_raster:u_raster}
# (the M10K word g_dram.u_dram holds abase/aqs: it changes the clock after
# sd_cur does, the same rule)
# (#819: "$r3d|g_dram.u_dram|*" matched nothing, the entity prefix missing:
# q[115] -> p12_mc[2][20] -0.070 ns single-cycle)
set sdc3 [get_registers "$r3d|sd_cur.* $r3d|gpu3d_dword:g_dram.u_dram|*"]
set p12c [get_registers "$r3d|p12_ma\[*\] $r3d|p12_mc\[*\]"]
set_multicycle_path -setup 2 -from $sdc3 -to $p12c
set_multicycle_path -hold 2 -from $sdc3 -to $p12c
# sd_cur takes sd_nx only when the walker loads a span (nx_full set), and
# sd_nx is written only while nx_full is clear (gpu3d_front: fe_wr needs
# !nx_full): at an edge where sd_cur captures, sd_nx does not change, so the
# new sd_nx of a write edge never meets a capture and the hold check has
# nothing to protect. Setup stays single-cycle (#519 -0.05 ns, #551 -0.027 ns
# hold at the fast corner, the copy's delay under the skew).
set_false_path -hold -from [get_registers "$r3d|sd_nx.*"] -to $sdc3
# p12_ma/p12_mc load straight from sd_nx at a span load (raster C15, 2026-10-29), the same edge as sd_cur: no hold to protect
set_false_path -hold -from [get_registers "$r3d|sd_nx.*"] -to $p12c
# gpu3d_front's coverage divider (gpu3d_div4 u_epdiv with DH and NH: it keeps no copy of its operands, but reads them
# from the span stage's registers in every step). ps_ylen, ps_xlen and ps_neg load at the end of SS_EPS, ep_sx and ep_neg
# at the end of SS_EP; SS_EPM sets the start register, the start clears the remainder and the quotient, and only the step
# after that takes the operands: two clocks or more after any of them has changed, and they hold until the divider is done. The
# timing analysis gave the way from them one clock: multiplier, adder, bit select and two subtractions into n_lo[0]
# (#4338: ep_sx[8] -> n_lo[0] -0.395 ns at slow 0C). tools/netopt/twoclock.py proves it on the synthesis's netlist in
# every netlist build (letter Z); in simulation gpu3d_div4 stops on an operand that changes while it runs.
set epf {*|gpu3d_front:u_front}
set epo [get_registers -nowarn "$epf|ep_sx\[*\]* $epf|ep_neg $epf|ep_neg~* $epf|ps_neg $epf|ps_neg~* $epf|ps_ylen\[*\]* $epf|ps_xlen\[*\]*"]
set epr [get_registers -nowarn "$epf|gpu3d_div4:g_dsep.u_epdiv|r\[*\]* $epf|gpu3d_div4:g_dsep.u_epdiv|n_lo\[*\]*"]
if {[get_collection_size $epo] > 0 && [get_collection_size $epr] > 0} {
    set_multicycle_path -setup 2 -from $epo -to $epr
    set_multicycle_path -hold 1 -from $epo -to $epr
}
# x_vwr (core_top_ds: the clk_sys -> clk_mem write chain FIFO, nds_dcfifo):
# its Gray pointers cross between clk_sys and clk_mem, which are timed as one
# group, so STA held wgray -> s_w2r's first flop to the nearest 2:3 edge pair
# (~5 ns; #901 -0.034 ns on wgray[4]). A Gray crossing needs its bits' delays
# within one period of either clock, not an edge relationship: bounded at
# 9.0 ns (under clk_mem's 9.95), hold not required (-5 ns), as clk_cpu above.
set vwr {*|nds_dcfifo:writes}
set_max_delay -from [get_registers "$vwr|wgray\[*\]"] -to [get_registers "$vwr|nds_sync:s_w2r|s0\[*\]"] 9.0
set_min_delay -from [get_registers "$vwr|wgray\[*\]"] -to [get_registers "$vwr|nds_sync:s_w2r|s0\[*\]"] -5.0
set_max_delay -from [get_registers "$vwr|rgray\[*\]"] -to [get_registers "$vwr|nds_sync:s_r2w|s0\[*\]"] 9.0
set_min_delay -from [get_registers "$vwr|rgray\[*\]"] -to [get_registers "$vwr|nds_sync:s_r2w|s0\[*\]"] -5.0
set_max_delay -from [get_registers "$vwr|pgray\[*\]"] -to [get_registers "$vwr|nds_sync:s_p2w|s0\[*\]"] 9.0
set_min_delay -from [get_registers "$vwr|pgray\[*\]"] -to [get_registers "$vwr|nds_sync:s_p2w|s0\[*\]"] -5.0
# The timers' free-running visit slot is no path to the CPU's read register (nds_sys ff_rd): ff_rd's timer word is used
# only after io_req && d_tmr (io_hit), and io_req && d_tmr implies io_tmr (sys_timers acc: io_pre on the timer address,
# checked in nds_fabric and nds_sys), which selects the RAM's address from acc_i, not slot (rel15 #2718 1asR: slot ->
# the timer RAM's address (fanout 105) -> the update -> ff_rd -0.484 ns, -0.629 at 0C). slot -> the RAM write and the
# irq / cascade registers keep their one-clock check
set tsl [get_registers -nowarn "*|sys_timers:u_tmr|slot\[*\]*"]
set tfr [get_registers -nowarn "*|nds_sys:u_sys|ff_rd\[*\]*"]
if {[get_collection_size $tsl] > 0 && [get_collection_size $tfr] > 0} {
  set_false_path -from $tsl -to $tfr
}
post_message -type info "Timer slot -> ff_rd false path: [get_collection_size $tsl] -> [get_collection_size $tfr]"
