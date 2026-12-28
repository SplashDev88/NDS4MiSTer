// Bus fabric of the integrated DS system (docs/phase2-integration.md,
// "Bus fabric"). Everything the CPUs and DMA reach outside the ARM9's TCMs
// and caches and the ARM7's fast RAMs goes through here, one access at a
// time:
//   masters, highest priority first: DMA (both CPUs' channels, nds_sys),
//   the ARM9 bus (arm9_mem), the ARM7's slow path (nds_arm7_port), the
//   sound engine's sample fetches (ARM7 map, reads only)
//   targets, decoded per CPU map (melonDS NDS::ARM9Read32/ARM7Read32):
//     main RAM (external, through a 16-byte line buffer per master class),
//     shared WRAM, ARM7 WRAM, BIOS9, BIOS7, boot ROM (port B of their
//     RAMs), I/O (nds_io), palette and OAM (CPU copies here, writes also go
//     to the 2D engine), VRAM (nds_vram), the GBA slot (empty)
// Every master holds its request until ack; read data comes with ack.
// DMA halfwords: data in [15:0] both ways (sys_dma's convention).
//
// Main RAM: reads fetch the aligned 16 bytes into the requesting class's
// line buffer (ARM9, ARM7, DMA), so a cache-line fill (eight word reads) or
// sequential ARM7 fetches cost two or four external reads. Any write to
// main RAM invalidates the buffers holding its line.
module nds_fabric #(
    // 1: no OAM copy here: a CPU OAM read waits in S_GO for the 2D engine's OAM read port (oam_cre/oam_cgnt,
    // the word in oam_cq; nds_top OAM_SHARE); 0: the copy u_oamc
    parameter integer OAM_SHARE = 0,
    // 1: the boot ROM is in the external SRAM at byte 0x1E000 (loaded with the BIOS, nds_top BOOT_SRAM),
    // read-only like the BIOS; 0: the M10K boot ROM on port B (boot_q)
    parameter integer BOOT_SRAM = 0,
    parameter integer MR_BLOCK = 0,     // 1: the ARM9's 32-byte main-RAM blocks (a9_n8; docs/phase2-integration.md, burst path)
    parameter integer A9_BW = 1,        // 0: the ARM9 asks for blocks only to read (arm9_mem without EVBW): no block writes
    parameter integer A7_FIRST = 1,     // 1: an ARM7 main-RAM request goes before an ARM9 one (DS, hwref run 30; ds-rules)
    // 1: an ARM7 request goes before an ARM9 DMA unit. On the DS the ARM7's I/O
    // is on the ARM7's own bus, which ARM9 DMA never holds, and on main RAM the
    // ARM7 side has priority over the ARM9 side (A7_FIRST, hwref run 30), where
    // ARM9 DMA is. Without this a long ARM9 DMA held the ARM7 off its registers
    // and main RAM for up to 300K clocks (gsdd-title). ARM7 DMA still goes
    // first, as it owns the ARM7's bus
    parameter integer A7_IO = 0,
    // 1: a DMA unit (dm_unit) reads main RAM and writes dm_dst in one grant,
    // one ack (docs/phase2-integration.md "DMA_UNIT")
    parameter integer DMA_FAST = 0,
    // 1 (with DMA_FAST): while a unit's write waits for its target, the next
    // source quad is read into a second DMA line on the idle main-RAM port, as
    // the sound side path does (docs/phase2-integration.md "DMA read-ahead")
    parameter integer DMA_RA = 0,
    // DMA units start no closer than the DS's measured rate for their route
    // (0: no floor). In eighths of a clk_sys: the GX FIFO 80 (5.00 system
    // cycles a word, hwref run 35), other I/O and the GX command ports 34
    // (2.07-2.08, run 35), VRAM 51 (3.15, run 4), palette and OAM 52 (3.2,
    // run 4). Any nonzero value turns the table on
    parameter integer DMA_B8 = 0,       // 1 (with DMA_RA, MR_BLOCK): DMA lines of 32 bytes read as one PSRAM burst (~38 clk, not 2 x ~33)
    // DMA_B16 (with DMA_RA and DMA_B8; the main-RAM port's mr_n16): four DMA lines of 32 bytes, slot 2 + address bits 6:5,
    // and a read-ahead of two lines on one request when the run needs both. The next pair is asked for as soon as the last
    // read-ahead ends and the DMA has left the pair it replaces (the unit's line is its pair's first)
    parameter integer DMA_B16 = 0,
    parameter integer DMA_PACE = 0,
    // DMA_PCR: a unit that starts late (its line had to be read) gives up to this many clocks of its lateness to the units
    // after it, so a run's average is the DS's. 0: the floor counts from the late start, and each line's wait stays in the total
    parameter integer DMA_PCR = 0,
    // the GX FIFO route's floor in eighths of a clk_sys. The DS's cost is per FIFO entry (run 37, ds-rules
    // row 52): 2.08 system cycles a word with 0-1 entries, 5.00 with 4 packed; 80 (10 clk) is the 4-entry
    // case; 34 (4.25 clk, as the I/O route) the 0-1-entry case, 98% of MKDS's GX DMA words (2% have 2)
    parameter integer DMA_PACE_GX = 80,
    // 1 (with DMA_FAST): a unit's word to the GX FIFO or a command port
    // (0x04000400-0x040005FF) is posted straight to the geometry engine
    // (dx_valid) instead of through nds_io: the unit is done once the engine
    // takes it, and an ARM9 access to 0x04000320-0x04000FFF waits until the
    // engine has the word (docs/phase2-integration.md "DMA GX posting")
    parameter integer DMA_GX = 0,
    // 1 (with MR_BLOCK and nds_psram CWF): an ARM9 line fill asks main RAM for its line from the missed word (the
    // burst wraps at the line's end); a DMA line still starts at its word 0, aligned here (nds_psram no longer aligns)
    parameter integer A9_CWF = 0,
    // 1: a DMA's single-word write to main RAM is posted: acked from S_GO, its word goes to main RAM on the idle port
    // (pw); every main-RAM access, the sound side path and the read-ahead wait while it's pending (VRAM->main units
    // waited ~4.3 clk for mr_ack; docs DMA route overheads)
    parameter integer DMA_PW = 0,
    // 1 (with DMA_PW, B_BLK's block writes): a DMA's writes to consecutive main-RAM addresses from a line's start are
    // gathered; the whole line goes out as one block write (23.7 clk_sys for 8 words, a single write of any width 12:
    // sim/pocket/psram_eq/mrpace.sh) while the next one gathers in the other half of the buffer. A part of a line (the
    // run's end, a write elsewhere, an access of anyone to that line, 15 clocks without a unit) goes out word by word
    // BLK_ST: an ARM9 block read (a9_n8) outside main RAM without a request a word. Bit 0, palette and OAM: the next word's
    // address goes out as this one is taken, 2 clocks a word instead of 3 (LDM8 from OAM 14.2 system cycles, the DS's 11.1).
    // Bit 1, VRAM: one request (vr_n8, nds_vram VR_CBLK), a word with each vr_rv (LDM8 31.8, the DS's 19.1)
    parameter integer BLK_ST = 0,
    parameter integer DMA_WG = 0,
    // A9_WG (with DMA_PW and the port's block writes): the same buffer takes the ARM9's word stores into main RAM: its write
    // buffer's (STM, STR runs) and its evicted lines' words, which each held the PSRAM for a whole write (12 clk_sys: STM8
    // 48.0 system cycles, the DS's 23.0; a dirty line 96 clk_sys). A store that doesn't go on from the gathered words passes
    // them unless it is to their line or can itself start a line. Bit 1: a gather may also start at a line's middle, and four
    // words go out as one 4-word block (mr_w4), so a half-dirty line or an STM4 is not four single writes in a row
    // Bit 2: a line the ARM9 fills takes it the DS's 46 clk_sys (23.0 system cycles an STM8, ds-probes-20261222): after the line's last word its
    // next access waits until 46 clocks from the line's first word, as behind the DS's write buffer. Everyone else goes on
    parameter integer A9_WG = 0,
    // 1: a palette or OAM write ends in S_DONE straight from S_GO (pal_we/oam_we are S_GO's); S_RAM is for reads
    parameter integer PO_WD = 0,
    // Timing only (nds_top FAB_TM; #4403), the same outputs on the same clock:
    // GSEL (rows sys_dma e_src -> addr, arm9_mem k -> ugw): which master's request the registers load is told without the DMA's hit test
    //   and without the ARM9's request: they only say whether anyone is granted. Where someone is, the choice is grant's (gs below)
    // UGO (addr -> addr): a DMA unit's write loads addr on its own test (u: a read, no block, not the GX hold's, a DMA line)
    // IOHQ (addr -> nds_gpu3d fog_color): io_req's two address tests from registers (io_go2: addr and cpu are the clock before's), io_cr
    parameter integer GSEL = 0, UGO = 0, IOHQ = 0,
    // FQ3 (#4413; with the three above): a DMA unit's hit test has tag compares of its own, on addr alone (row sd_st.SD_MAIN -> addr:
    //   the sound side path's address shares t_eq5's); ugw's address test from where the ARM9 keeps the write (a9_gx; row arm9_mem
    //   st -> ugw); io_cr's register holds the I/O space's test too (row addr -> fog_color)
    parameter integer FQ3 = 0,
    // UGA (#4422; with UGO): the rest of that handoff (be, wdata, we, ul, u) is loaded by u_go, too, not by lb_hit: row
    // sd_st.SD_MAIN -> be. FQ3 took sd_st out of addr alone
    parameter integer UGA = 0,
    parameter integer ACKQ = 0,             // timing only: the ARM9's answer from the state's registers (a9_ackq)
    // DMA_IOF bit 0: a DMA unit's I/O write is acked (dm_ack) with io_ack in S_WAIT and goes back to S_IDLE, without
    // S_DONE; bit 1: a DMA unit's posted GX-port write (DMA_GX) the same with dx_ready in S_GO. main->I/O units took
    // 6 clk_sys (3.00 system cycles, the DS's 2.07; GX command port 3.00 vs 2.08). io_ack is nds_io's register
    // bit 2: an ARM9 DMA unit's write to a display register (0x000-0x07F of either 2D engine: HBlank DMA's targets) is
    // done in S_GO with its request: nds_io always answers these a clock later and no hold reaches them (the GX port,
    // VRAMCNT behind posted VRAM writes, sound and WiFi do wait: they keep S_WAIT). 4 clk_sys a unit (the DS's 4.12);
    // DMA_RA's line is then read from the write's first clock. The late io_ack falls in S_IDLE, where nothing reads it
    parameter integer DMA_IOF = 0,
    // SS_Q: the save states' copy of a register write (ss_keep, below) goes to the SRAM from a queue, while the machine
    // goes on. Without it every write to 0x000-0x3FF, by either CPU or a DMA, held the bus for the SRAM's write (6
    // clk_sys a halfword, and its arbiter). A write to the register written last merges with it; 32 more wait behind; a
    // write that finds no room waits in S_FR. The save program's own SRAM accesses wait for the queue to empty
    parameter integer SS_Q = 0,
    // SQ_T (with SS_Q): what ss_keep and sq_eq ask of addr comes from two registers, a clock after addr: every state that
    // uses them comes at least a clock after addr loaded (checked below). Timing only (#4394: addr -> sq_td -1.259 ns)
    parameter integer SQ_T = 0,
    // SS_FRO (with SS_Q): a save state's request (ss_win: it comes at any clock, the game running) makes the machine's SRAM
    // accesses wait for the queue only from the next access on. Without it a request in the middle of one gave the SRAM's
    // port to the queue with copies waiting: that access's end counted as the queue's (the copy never written), and a write
    // of a low half went on with the copy's high half beside it (sim/ds/ss_frown)
    parameter integer SS_FRO = 0,
    // RDZ (nds_io RDZ): io_rdata and io_rdlo are 0 but in io_ack's clock, so they need no gate here; the 3D engine's word (gxp_rdata) comes
    // with gx_on, a WiFi read's halves that are nds_vram's word with wf_vr, both in io_ack's clock. The read word is then an OR of
    // six cells a bit, seven in the lower half, each of up to six signals: that grouping is fixed (keep), as Quartus by itself takes
    // more, smaller ones (docs/results/room-io-rdz-20261224)
    parameter bit RDZ = 0,
    // GX_REL: an ARM9 access waiting on the geometry engine gives the bus to another master that asks, so only the
    // ARM9 waits (GBATEK: a full GX FIFO pauses the ARM9; melonDS stalls only the CPU; ds-rules R395, GBATEK-derived,
    // unmeasured). Two waits:
    //  - in S_GO: its posted GX-port write while the engine's port is not ready, or a 3D-register access held by
    //    gx_hold behind a posted word (nothing sent yet: back to S_IDLE, the ARM9 granted again later);
    //  - in S_WAIT: its read of the engine's register file (0x620-0x6A3: test results, clip and vector matrices),
    //    which waits until the engine has run every entry the timing model executed (gpu3d_geom; 63-90K clk at the
    //    start of NSMB's new-game intro frames, which kept DMA1's HBlank scroll table ~17 lines late). The read is
    //    parked (pk): the machine goes on, nds_io keeps the answer apart from io_ack (gx_park, gxp_done) and the
    //    ARM9 gets it with a9_ack in whatever state the machine is; until then the ARM9 is not granted and any other
    //    access to the 3D block (0x320-0x7FF) waits in S_GO.
    // 0: the machine holds the bus for the whole wait (as before)
    parameter integer GX_REL = 1,
    // SN_FIRST: the sound unit's memory access is granted before every other master's, DMA included. On the DS the
    // SPU fetches on the ARM7 bus ahead of the CPU (R280: +3.9 % on the ARM7's own accesses) and an ARM9 DMA never
    // holds it; here one fabric serves every master, and a DMA was granted before sound: Golden Sun's title DMA
    // from LCDC VRAM to main RAM (0x0686xxxx -> 0x0218xxxx) kept one sound read waiting > 65K clk, 30+ steps of
    // 2,048, so steps went late and the output buzzed (CAP50). Sound asks one word at a time, a few hundred
    // thousand words a second at most, so the others lose little. 0: DMA first (as before)
    parameter integer SN_FIRST = 1,
    // DMA_PMM (clk_sys, 0 off, <= 63): a DMA's main->main read is granted no sooner than DMA_PMM clocks after the
    // last one (the DS's 18 system cycles a word, unitmem DMAMM: 36; the core took 7.62). Only that read waits;
    // its write and the other masters are not held, and the DMA's own CPU stays out as in DMA_PACE's gap
    parameter integer DMA_PMM = 0,
    // DMA_PMM16: the same floor for a 16-bit unit (the DS's 16 system cycles a halfword, R132: 32 with DMA_PMM 36)
    parameter integer DMA_PMM16 = DMA_PMM * 8 / 9,
    // DMA_RAW (with DMA_RA): the read-ahead also starts in the clock after a DMA unit's write to a target other than
    // main RAM (palette, OAM, I/O, the GX port: they end in S_DONE without S_WAIT, where it started before), so the next
    // source line comes while units hit the current one (16-bit main->palette: 6.4 -> ~4 clk a unit; the DS 4.2)
    parameter integer DMA_RAW = 0,
    // DMA_VRP: a DMA unit's VRAM write is offered to nds_vram already in S_GO and ends there (S_DONE) when nds_vram
    // takes it in that clock (vr_wack: posted, or staged as a half), not through S_WAIT and the registered ack: a
    // 16-bit main->VRAM unit 6 -> 4 clk (the DS 4.1); vr_wpost marks that clock for nds_top's VRAM write pulse.
    // Bit 0: the DMA; bit 1: the ARM9's stores too (STM of 8: 48 -> 32 clk; the DS 38); bit 2: the ARM9's reads asked for in S_GO
    parameter integer DMA_VRP = 0,
    // DMA_UALL (with DMA_FAST; plan-next 16.15): every unit sys_dma marks (UALL: 16-bit too, and sources other than
    // main RAM) is read and written in one grant: a read that ends in S_DONE hands over to the unit's write there
    // (16-bit: the half read, both lanes; the destination's half enabled) and dm_ack comes once, with the write.
    // The 32-bit main-RAM units keep their earlier handoffs (a line hit in S_GO, the fill's last beat). 0: as before
    parameter integer DMA_UALL = 0,
    // GBA_SLOT (docs/results/gba-slot-20261219): with gb_on (a .gba in the slot) an access to 0x08000000-0x0AFFFFFF by the
    // CPU EXMEMCNT bit 7 gives the slot (gb_own7) goes to nds_gbaslot (gb_req, held until gb_ack; the read's word comes
    // with gb_dv: gb_rdata, the ROM cache's, when gb_rom, else nds_vram's save-port answer on vr_rdata); the other CPU
    // reads 0 and its writes do nothing (melonDS). Without gb_on the slot reads all ones, as with 0 (ds-rules R127)
    // 1: the ARM7's 0x00018000-0x0001BFFF is the SRAM's 0x28000 (the cheats' program and codes, sw/cheats)
    parameter integer CHEATS = 0,
    parameter integer GBA_SLOT = 0,
    // 1 (with DMA_B16): the read-ahead holds the unit's own line and makes the next line and the next pair with one adder,
    // not two, and two line compares fewer (docs/results/room-cuts-20261223)
    parameter integer RA_ADD1 = 0,
    // 1 (with SS_Q): the kept registers' write queue in two M10K blocks, its read registered: the same clocks (its head goes out two
    // clocks after the pointers moved at the earliest, and is read again in the one between)
    parameter integer SQ_M10K = 0,
    // 1: the posted DMA word and the sound side path's read word are one register: the two never run at once
    parameter integer PWSD = 0,
    // PWL: timing only (#4505: addr -> pw_a, -2.84 ns; #4518: pw_a[2], pw_a[3] -0.067). Nobody reads pw_a, pw_g, pw_be and pw_own while no word waits (pw_v 0), so they load
    // in every such clock, not on the gather's address compares; and gt is the address of whatever leaves the buffer (g_full: g_nx has
    // compared it with addr), so gn alone chooses between gt and addr. With DMA_WG: a DMA's word with gn != 0 waits (wg_wait)
    parameter bit PWL = 0
) (
    input  logic        clk,
    input  logic        rst,
    input  logic [1:0]  wramcnt,
    input  logic        pb_busy,        // the ARM7 data side has the RAMs' port B this cycle
    // DMA (nds_sys)
    input  logic        dm_req,
    input  logic        dm_we,
    input  logic        dm_cpu,
    input  logic        dm_size32,
    input  logic [31:0] dm_addr,
    input  logic [31:0] dm_src,             // sys_dma's source register: dm_addr whenever !dm_we (the hit test's address)
    input  logic        dm_pair,            // DMA_PAIR (sys_dma): a word that is two 16-bit units: the pace charges two
    input  logic        dm_unit,            // DMA_FAST: dm_addr (main RAM) is read and the word written to dm_dst
    input  logic [1:0]  dm_ln,              // DMA_B16: the lines the run reaches after this unit's (sys_dma m_ln)
    input  logic        dm_more,            // DMA_RA: the run goes past this unit's quad
    input  logic [31:0] dm_dst,
    output logic        dx_valid,           // DMA_GX: io_addr/io_wdata to the geometry engine
    input  logic        dx_ready,
    input  logic        dx_idle,            // DMA_GX: no posted word waits in the engine's port
    input  logic [31:0] dm_wdata,
    output logic        dm_ack,
    output logic [31:0] dm_rdata,
    // ARM9 bus (arm9_mem)
    input  logic        a9_req,
    input  logic        a9_we,
    input  logic [31:0] a9_addr,
    input  logic [3:0]  a9_be,
    input  logic        a9_gx,              // FQ3: the ARM9's request writes 0x04000400-0x040005FF (arm9_mem b_gx)
    input  logic [3:0]  a9_tmr,             // the ARM9's request writes its timer n (one-hot, a register: cpu_domain b9_tmr)
    input  logic [31:0] a9_wdata,
    output logic        a9_ack,
    output logic        a9_pre,             // a read's a9_ack (a block's first a9_rvalid) comes with the next clock (arm9_mem RDP)
    output logic [31:0] a9_rdata,
    // MR_BLOCK: a9_n8 asks for the 32-byte line of a9_addr. A read returns
    // words 0..7 on a9_rvalid (a9_ack with the last), from any target: main
    // RAM as one block, anything else (BIOS, WRAM, VRAM, ...: arm9_mem's
    // fills are n8 wherever the line is cached) as 8 single reads. A write
    // (main RAM only) takes a word per a9_wnext pulse (a9_wdata shows the
    // next one the cycle after) and acks with the eighth
    input  logic        a9_n8,
    output logic        a9_rvalid,
    output logic        a9_wnext,
    // ARM7 slow path (nds_arm7_port)
    input  logic        a7_req,
    input  logic        a7_we,
    input  logic [31:0] a7_addr,
    input  logic [3:0]  a7_be,
    input  logic [31:0] a7_wdata,
    output logic        a7_ack,
    output logic [31:0] a7_rdata,
    // sound sample fetches and capture writes (ARM7 map, words)
    input  logic        sn_req,
    input  logic        sn_we,
    input  logic [31:0] sn_addr,
    input  logic [31:0] sn_wdata,
    output logic        sn_ack,
    output logic [31:0] sn_rdata,
    // main RAM (external): request held until ack; reads return the four
    // words of the aligned 16 bytes on rvalid
    output logic        mr_req,
    output logic        mr_we,
    output logic [21:2] mr_addr,
    output logic [3:0]  mr_be,
    output logic [31:0] mr_wdata,
    input  logic        mr_ack,
    input  logic        mr_rvalid,
    input  logic [31:0] mr_rdata,
    // a 32-byte block (MR_BLOCK): a read returns its 8 words on rvalid; a
    // write takes mr_wdata on each mr_wnext pulse (8), then acks
    output logic        mr_n16,             // DMA_B16: with mr_n8, 64 bytes from a 64-byte boundary, in address order
    output logic        mr_n8,
    output logic        mr_w4,              // A9_WG bit 1: with mr_n8 and mr_we, 4 words from a 16-byte boundary
    input  logic        mr_wnext,
    // shared WRAM, ARM7 WRAM, BIOS7, BIOS9 (0x1C000) in the external SRAM (nds_fr_arb; SRAM
    // byte addresses as nds_arm7_port lists them): request held until done
    input  logic        ss_mode, ss_win,
    input  logic        ch_win,             // CHEATS: the cheats' trap is up (nds_ss ctrap): their window takes the ARM7's writes
    output logic        fx_req,
    output logic        fx_we,
    output logic [17:2] fx_addr,
    output logic [3:0]  fx_be,
    output logic [31:0] fx_wdata,
    input  logic        fx_done,
    input  logic [31:0] fx_rdata,
    // RAM port B (address/write this cycle, data next cycle)
    output logic [10:0] boot_addr,
    input  logic [31:0] boot_q,
    output logic [31:0] ram_wdata,
    // I/O hub: one-cycle request, ack (with data) one or more cycles later
    output logic        io_cart_hit,
    output logic [2:0]  io_cart_reg,
    output logic        io_req,
    output logic        io_cr,      // IOHQ: io_req on the ARM9's 0x04000340-35F, the region from a register (nds_gpu3d's clear, fog and alpha registers)
    output logic        io_pre,     // io_req without the GX hold: for what only reads (the timers' visit), off g_busy's path
    output logic        io_tmr,     // io_pre on a timer (0x100-0x10F), from a register: the timers' visit (RC11 #2438: st.S_GO -> the timer RAM -1.68)
    output logic        io_cpu,
    output logic        io_we,
    output logic [3:0]  io_be,
    output logic [23:2] io_addr,
    output logic [31:0] io_wdata,
    input  logic        io_ack,
    input  logic [31:0] io_rdata,
    // GX_REL: the parked ARM9 read of the geometry engine's register file (nds_io)
    output logic        gx_park,    // a read is parked, or parks this clock: nds_io answers it on gxp_done, not io_ack
    input  logic        gxp_done,   // its answer (one clock), with gxp_rdata
    input  logic [31:0] gxp_rdata,
    // VRAM controller CPU port: request held until ack
    output logic        vr_req,
    output logic        vr_n8,          // BLK_ST bit 1: the read is a block, to the end of its line
    input  logic        vr_rv,          // its words, vr_ack with the last (BLK_ST bit 1 off: ignored)
    input  logic        vr_wack,        // DMA_VRP: nds_vram takes the write offered this clock (its wb_ack)
    output logic        vr_wpost,       // DMA_VRP: a DMA unit's VRAM write taken in S_GO (nds_top's write pulse)
    output logic        vr_cpu,
    output logic        vr_dma,             // the VRAM request is a DMA's (nds_vram VR_PF)
    output logic        vr_we,
    output logic [23:2] vr_addr,
    output logic [3:0]  vr_be,
    output logic [31:0] vr_wdata,
    input  logic        vr_ack,
    input  logic [31:0] vr_rdata,
    // GBA_SLOT: the slot (nds_gbaslot); its address, data, byte enables and direction are vr_*'s
    input  logic        gb_on,
    input  logic        gb_own7,
    output logic        gb_req,
    output logic [25:0] gb_addr,
    input  logic        gb_ack,
    input  logic        gb_dv,
    input  logic        gb_rom,
    input  logic [31:0] gb_rdata,
    input  logic [1:0]  wf_vr,
    input  logic        gx_on,
    input  logic [15:0] io_rdlo,
    // palette and OAM writes to the 2D engine (the OAM's CPU copy is kept
    // here; palette reads come from the 2D engine's copy 0, pal_cq: word
    // po_waddr, the clock after)
    input  logic [31:0] pal_cq,
    output logic        oam_cre,            // OAM_SHARE: the read of word po_waddr, held until oam_cgnt
    input  logic        oam_cgnt,
    input  logic [31:0] oam_cq,
    output logic        pal_we,
    output logic        oam_we,
    output logic [8:0]  po_waddr,
    output logic [31:0] po_wdata,
    output logic [3:0]  po_be,
    // write monitor (simulation traces): one pulse per completed write
    output logic        mon_we,
    output logic [1:0]  mon_master,     // 0 DMA, 1 ARM9, 2 ARM7, 3 sound
    output logic        mon_cpu,
    output logic [31:0] mon_addr,
    output logic [3:0]  mon_be,
    output logic [31:0] mon_wdata,
    // timer register writes, decoded on the grant edge from the request
    // being latched and so a register in the cycle the I/O request goes out
    // (S_GO): bit {cpu, index} for a write to 0x4000100 + 4 * index. The
    // same decode as nds_sys's (timing: #519, the address into the timers)
    output logic [7:0]  io_tmr_oh
);
    // ---------------------------------------------------------------- request
    typedef enum logic [3:0] {
        T_NONE, T_MAIN, T_SWRAM, T_WRAM7, T_BIOS9, T_BIOS7, T_BOOT, T_IO,
        T_PAL, T_OAM, T_VRAM, T_GBA
    } tgt_t;
    typedef enum logic [2:0] { S_IDLE, S_GO, S_RAM, S_MAIN, S_FILL, S_WAIT, S_DONE, S_FR } st_t;

    st_t         st;
    logic [1:0]  mst;           // master
    logic        cpu, we;
    logic [31:0] addr, wdata, rdata;
    logic [3:0]  be;
    tgt_t        tgt;
    logic [12:0] sw_a;          // shared WRAM word index for this map
    logic        sw_ok;

    // decode of the latched request
    always_comb begin
        tgt = T_NONE;
        sw_ok = 1'b1;
        sw_a = addr[14:2];
        // shared WRAM views (melonDS MapSharedWRAM)
        if (!cpu) case (wramcnt)
            2'd0: sw_a = addr[14:2];
            2'd1: sw_a = {1'b1, addr[13:2]};
            2'd2: sw_a = {1'b0, addr[13:2]};
            default: sw_ok = 1'b0;
        endcase else case (wramcnt)
            2'd0: sw_ok = 1'b0;
            2'd1: sw_a = {1'b0, addr[13:2]};
            2'd2: sw_a = {1'b1, addr[13:2]};
            default: sw_a = addr[14:2];
        endcase
        // (the BIOS's and the boot ROM's mirrors: the top bit or an all-zero region picks them, addr[15] which)
        if (!cpu) begin
            if (addr[31]) tgt = addr[15] || addr[14] ? T_BOOT : T_BIOS9;     // (0xFFFF4000-7FFF, the ARM7's 0xC000-FFFF: the save states' program)     // 0xFFFF0000, 0xFFFF8000-0xFFFF9FFF
            else case (addr[30:24])
                7'h02: tgt = T_MAIN;
                7'h03: tgt = ss_mode && addr[23] ? T_WRAM7 : sw_ok ? T_SWRAM : T_NONE;   // (ss_mode: the ARM9 sees the whole SRAM at 0x03800000)
                7'h04: tgt = T_IO;
                7'h05: tgt = T_PAL;
                7'h06: tgt = T_VRAM;
                7'h07: tgt = T_OAM;
                7'h08, 7'h09, 7'h0A: tgt = T_GBA;
                default: tgt = T_NONE;
            endcase
        end else begin
            case (addr[31:24])
                8'h00: tgt = addr[15] ? T_BOOT : T_BIOS7;        // 0x00000000-0x00003FFF, 0x00008000-0x00009FFF
                8'h02: tgt = T_MAIN;
                8'h03: tgt = (addr[23] || !sw_ok) ? T_WRAM7 : T_SWRAM;
                8'h04: tgt = T_IO;                         // 0x04800000 wifi: nds_io's D_WIFI
                8'h06: tgt = T_VRAM;
                8'h08, 8'h09, 8'h0A: tgt = T_GBA;
                default: tgt = T_NONE;
            endcase
        end
    end

    // byte writes by the ARM9 to palette, VRAM and OAM are ignored
    wire byte_w   = be == 4'b0001 || be == 4'b0010 || be == 4'b0100 || be == 4'b1000;
    wire drop_w9  = we && !cpu && mst != 2'd0 && byte_w && (tgt == T_PAL || tgt == T_OAM || tgt == T_VRAM);

    // ---------------------------------------------------------------- line buffers
    logic [1:0]   cls;           // 0 ARM9, 1 ARM7 and sound, 2 DMA (3: DMA_RA's second DMA line)
    logic         dsl;           // DMA_RA: the DMA's line is slot 3
    // BIT5 (DMA_RA with 32-byte lines): a DMA line sits in slot 2 + its address bit 5, so a unit's line and the
    // read-ahead's (the next one) are always in different slots and the slot needs no choosing: d3 is the source's bit 5,
    // the read-ahead's slot its own line's. Tags keep bits 21:6. Differs from the free choice only when DMA channels
    // that preempt each other use two lines with the same bit 5 (one more line fill; core-vs-ds R130 row)
    localparam bit BIT5 = DMA_RA != 0 && DMA_B8 != 0;
    localparam bit B16 = BIT5 && DMA_B16 != 0;
    localparam int NS = B16 ? 6 : 4;            // the lines: ARM9, ARM7 and sound, DMA's two or four
    logic [21:5]  raq;           // B16: the read-ahead's first line, its size, and the line of it that is arriving
    logic         ran16, ra_h;
    wire  [1:0]   ra_s = {raq[6], ran16 ? ra_h : raq[5]};
    wire  [2:0]   ci;            // the access's line
    assign ci = B16 && cls[1] ? 3'd2 + {1'b0, addr[6:5]} : {1'b0, cls};
    assign cls = mst == 2'd0 ? {1'b1, dsl} : mst == 2'd1 ? 2'd0 : 2'd1;
    logic [NS-1:0] lb_v;
    logic [21:4]  lb_tag [NS];
    // each line's tag against the latched address: the hit and the write
    // invalidations share these compares
    typedef enum logic [1:0] { SD_IDLE, SD_MAIN, SD_FILL, SD_ACK } sd_t;
    sd_t         sd_st;
    // SD owns the memory port and excludes foreground MAIN lookups
    // until its response has retired.
`ifdef FAB_CAPTURE_TAG_OWNER_MUT
    wire [21:4] tag_compare_addr = addr[21:4];
`else
    wire [21:4] tag_compare_addr = sd_st == SD_MAIN ? sn_addr[21:4] : addr[21:4];
`endif
    logic [NS-1:0] t_eq5, t_eq;
    always_comb for (int c = 0; c < NS; c++) begin
        t_eq5[c] = B16 && c >= 2 ? lb_tag[c][21:7] == tag_compare_addr[21:7] && tag_compare_addr[6:5] == 2'(c - 2) : BIT5 && c >= 2 ? lb_tag[c][21:6] == tag_compare_addr[21:6] && tag_compare_addr[5] == (c == 3)
                                  : lb_tag[c][21:5] == tag_compare_addr[21:5];
        t_eq[c]  = t_eq5[c] && ((DMA_B8 != 0 && c >= 2) || lb_tag[c][4] == tag_compare_addr[4]);
    end
    wire          lb_hit = lb_v[ci] && t_eq[ci];
    logic [2:0]   fw;            // fill word (blocks: 0..7)
    logic         blk;           // the access is an ARM9 32-byte block
    logic [2:0]   bk;            // block write: words taken
    logic         rv9;           // block read: a word to the ARM9 this cycle
    // the lines' words in an MLAB at {class, word}: read with the address
    // being granted (S_IDLE), so a hit's word is there in S_GO
    logic [B16 ? 5 : DMA_B8 != 0 ? 4 : 3:0] lb_ra;
    logic [31:0]  lb_q;
    logic [1:0]   g_cls;
    logic [1:0]   g_w;
    logic         ra_fill;       // DMA_RA: a read-ahead's words arriving
    // its slot (2 + ra_sl): the DMA line the unit isn't using. dsl keeps naming the other one while it runs: during a
    // read-ahead only DMA reads that hit go, and only the other line can hit (the read-ahead's is invalid until it
    // ends, and no fill can make it valid: a DMA fill writes slot 2 + dsl), so their d3 is dsl again
`ifdef FAB_RASL_MUT
    wire          ra_sl = dsl;                                  // (mutant: the unit's own line)
`else
    wire          ra_sl = BIT5 ? ra_q[5] : !dsl;
`endif
    // DMA_B8: the two DMA lines hold 32 bytes each, words {1, slot, word}; the others keep 16 at {0, 0, class, word}
    generate if (B16) begin : g_lb16             // {1, slot, word}; the CPUs' at {0, 0, 0, class, word}
        gpu2d_mlab #(.W(32), .AW(6), .STYLE("M10K")) u_lb (.clk, .we((st == S_FILL && mr_rvalid && !blk) || (ra_fill && mr_rvalid)),
            .waddr(ra_fill ? {1'b1, ra_s, fw} : cls[1] ? {1'b1, addr[6:5], fw} : {3'd0, cls[0], fw[1:0]}), .wdata(mr_rdata),
            .raddr(lb_ra), .rdata(lb_q));
    end else if (DMA_B8 != 0) begin : g_lb8
        gpu2d_mlab #(.W(32), .AW(5), .STYLE("M10K")) u_lb (.clk, .we((st == S_FILL && mr_rvalid && !blk) || (ra_fill && mr_rvalid)),
            .waddr({ra_fill || cls[1], ra_fill ? ra_sl : cls[1] && cls[0], ra_fill || cls[1] ? fw[2] : cls[0], fw[1:0]}), .wdata(mr_rdata),
            .raddr(lb_ra), .rdata(lb_q));
    end else begin : g_lb4
        gpu2d_mlab #(.W(32), .AW(4), .STYLE("MLAB")) u_lb (.clk, .we((st == S_FILL && mr_rvalid && !blk) || (ra_fill && mr_rvalid)),
            .waddr(ra_fill ? {1'b1, ra_sl, fw[1:0]} : {cls, fw[1:0]}), .wdata(mr_rdata),
            .raddr(lb_ra), .rdata(lb_q));
    end endgenerate

    // ---------------------------------------------------------------- CPU palette/OAM copies
    logic [31:0] pal_q, oam_q;
    wire po_w = (st == S_GO) && we && !drop_w9;
    assign pal_q = pal_cq;
    generate if (OAM_SHARE == 0) begin : g_oamc
        nds_sdp_ram #(.AW(9)) u_oamc (.clk, .we((po_w && tgt == T_OAM) ? be : 4'd0), .waddr(addr[10:2]),
            .wdata(wdata), .raddr(addr[10:2]), .rdata(oam_q));
    end else begin : g_oams
        assign oam_q = oam_cq;
    end endgenerate
    assign pal_we   = po_w && tgt == T_PAL;
    assign oam_we   = po_w && tgt == T_OAM;
    assign po_waddr = addr[10:2];
    assign po_wdata = wdata;
    assign po_be    = be;

    // ---------------------------------------------------------------- RAM ports
    assign boot_addr  = addr[12:2];
    assign ram_wdata  = wdata;
    // SRAM: the target and address as S_GO found them (BIOS7 is read-only)
    assign fx_req   = SS_Q != 0 ? sq_on || fr_own : st == S_FR;
    wire  ch_a = CHEATS != 0 && cpu && addr[16];                       // (with tgt_q T_BOOT)
    wire  bt_w = ch_a ? ch_win : ss_win && addr[14];
    assign fx_we    = sq_on || we && tgt_q != T_BIOS7 && tgt_q != T_BIOS9 && (tgt_q != T_BOOT || bt_w);
    // save states (nds_ss): a write to a register that can't be read back goes into the SRAM too, after its answer, from the
    // same held address and data (S_FR with tgt_q T_IO): 0x000-0x3FF, 0xC00-0xFFF (BOOTCTL), 0x1000-0x13FF, the ARM7's sound
    // (0x400-0x5FF); of the 3D port only DISP_1DOT_DEPTH (0x610); not while the save program runs
    wire  ka = addr[23:13] == 11'd0 &&
               (addr[11:10] == 2'd0 || addr[11:10] == 2'd3 || cpu && addr[11:9] == 3'd2 || !cpu && addr[11:2] == 10'h184);
    logic ka_q, qa_q;                                                  // SQ_T: ka and sq_eq's compare, registered
    wire  ss_keep = tgt_q == T_IO && we && !ss_mode && (SQ_T != 0 ? ka_q : ka);
    assign fx_addr  = sq_on ? {4'b1000, sq_q[47:36]} : tgt_q == T_IO ? {4'b1000, cpu, addr[12:2]} :
                      tgt_q == T_WRAM7 ? {cpu ? 2'b00 : addr[17:16], addr[15:2]} : tgt_q == T_SWRAM ? {3'b010, sw_a} :
                      tgt_q == T_BIOS9 ? {6'b011100, addr[11:2]} :
                      (BOOT_SRAM != 0 || addr[14]) && tgt_q == T_BOOT ? (ch_a ? {4'b1010, addr[13:2]} : addr[14] ? {4'b1001, addr[13:2]} : {5'b01111, addr[12:2]}) : {4'b0110, addr[13:2]};
    assign fx_be    = sq_on ? sq_q[35:32] : be;
    assign fx_wdata = sq_on ? sq_q[31:0] : wdata;
    // SS_Q: the last write (sq_t*, where one to the same register merges), then the queue; its head is on the SRAM while sq_on
    logic        sq_tv, sq_on;
    logic [11:0] sq_ta;
    logic [3:0]  sq_tb;
    logic [31:0] sq_td;
    logic [5:0]  sq_w, sq_r;
    wire  [47:0] sq_q;
    wire         sq_e  = sq_w == sq_r, sq_f = (sq_w ^ sq_r) == 6'd32;
    wire         sq_mv;
    generate if (SQ_M10K != 0) begin : g_sqm
        (* ramstyle = "M10K, no_rw_check" *) logic [47:0] sq_m [32];
        logic [47:0] sq_mq;
`ifdef FAB_SQM_MUT
        always_ff @(posedge clk) begin if (sq_mv) sq_m[sq_w[4:0]] <= {sq_ta, sq_tb, sq_td}; if (!sq_on) sq_mq <= sq_m[sq_r[4:0] + 5'd1]; end   // (mutant: the write after the head)
`else
        always_ff @(posedge clk) begin if (sq_mv) sq_m[sq_w[4:0]] <= {sq_ta, sq_tb, sq_td}; sq_mq <= sq_m[sq_r[4:0]]; end
`endif
        assign sq_q = sq_mq;
`ifndef ALTERA_RESERVED_QIS
        always_ff @(posedge clk) if (!rst && sq_on && sq_q !== sq_m[sq_r[4:0]]) $error("nds_fabric: the write queue's head is not the memory's (SQ_M10K)");
`endif
    end else begin : g_sql
        (* ramstyle = "MLAB, no_rw_check" *) logic [47:0] sq_m [32];
        always_ff @(posedge clk) if (sq_mv) sq_m[sq_w[4:0]] <= {sq_ta, sq_tb, sq_td};
        assign sq_q = sq_m[sq_r[4:0]];
    end endgenerate
`ifdef FAB_SSQ_MUT
    wire         sq_eq = sq_tv && sq_ta[10:0] == {addr[12:2]} && 1'b1;                       // (mutant: the other CPU's register merged)
`else
    wire         sq_eq = sq_tv && (SQ_T != 0 ? qa_q : sq_ta == {cpu, addr[12:2]});
`endif
`ifdef FAB_SSQ_FULL_MUT
    wire         sq_ok = SS_Q != 0;                                                           // (mutant: a write lost when the queue is full)
`else
    wire         sq_ok = SS_Q != 0 && (!sq_tv || sq_eq || !sq_f);
`endif
    wire         sq_ev = SS_Q != 0 && ss_keep && (iof_go || iof_io || st == S_DONE || st == S_FR);     // a kept write is answered (or waits)
`ifdef FAB_SSQ_PUSH_MUT
    assign       sq_mv = SS_Q != 0 && sq_tv && !sq_ev && sq_e && !sq_on;                      // (mutant: a write lost when the next comes before its copy goes out)
`else
    assign       sq_mv = SS_Q != 0 && sq_tv && (sq_ev ? !sq_eq && !sq_f : sq_e && !sq_on);   // the last write goes to the queue
`endif
    wire         ss_fr = ss_keep && !sq_ok;                                                   // S_FR: no queue, or no room in it
    // the machine's own SRAM access: not a kept write (it waits for room), and the save program's behind the queue
`ifdef FAB_SSQ_ORD_MUT
    wire         fr_own = st == S_FR && tgt_q != T_IO && !sq_on;                              // (mutant: the save program passes it)
`else
    logic        ssw_q;                                                                       // SS_FRO: the request as the access found it
    wire         ssw    = SS_FRO != 0 ? ssw_q : ss_mode || ss_win;
    wire         fr_own = st == S_FR && tgt_q != T_IO && !sq_on && !(ssw && (sq_tv || !sq_e));
    always_ff @(posedge clk) if (rst) ssw_q <= 1'b0; else if (st != S_FR) ssw_q <= ss_mode || ss_win;
`endif
    wire         fr_done = SS_Q == 0 ? fx_done : tgt_q == T_IO ? sq_ok : fx_done && fr_own;
    always_ff @(posedge clk) begin
        ka_q <= ka;
`ifdef FAB_SQT_MUT
        qa_q <= sq_ta[10:0] == {addr[12:2]};                                                  // (mutant: the other CPU's register merged)
`else
        qa_q <= sq_ta == {cpu, addr[12:2]};
`endif
    end
    // synthesis translate_off
    // SQ_T: where they are used, the registers equal the address's own answer (register writes: a BLK_ST block read
    // moves addr on in S_RAM, and nothing asks them there)
    always @(posedge clk)
        if (!rst && SS_Q != 0 && SQ_T != 0 && (iof_go || tgt_q == T_IO && we && (st == S_WAIT || st == S_DONE || st == S_FR))
            && (ka_q != ka || sq_tv && qa_q != (sq_ta == {cpu, addr[12:2]})))
            $display("nds_fabric: ERROR: SQ_T state %0d addr %08x: ka %b %b, qa %b, queue %03x at %0t", st, addr, ka_q, ka, qa_q, sq_ta, $time);
    // synthesis translate_on
    always_ff @(posedge clk) begin
        if (rst || SS_Q == 0) begin sq_tv <= 1'b0; sq_on <= 1'b0; sq_w <= 6'd0; sq_r <= 6'd0; end
        else begin
            if (sq_mv) sq_w <= sq_w + 6'd1;
            if (sq_ev && sq_ok) begin
                sq_tv <= 1'b1; sq_ta <= {cpu, addr[12:2]}; sq_tb <= sq_eq ? sq_tb | be : be;
                for (int b = 0; b < 4; b++) if (be[b]) sq_td[b*8 +: 8] <= wdata[b*8 +: 8];
            end else if (sq_mv) sq_tv <= 1'b0;
            if (sq_on) begin if (fx_done) begin sq_on <= 1'b0; sq_r <= sq_r + 6'd1; end end
            else if (!sq_e && !fr_own) sq_on <= 1'b1;
        end
    end

    // ---------------------------------------------------------------- state machine
    // DMA first; the CPUs and sound take turns (the last one served goes
    // behind the others), so a CPU running from slow memory can't starve
    // the other
    logic [3:0] grant;
    // DMA_RA: the DMA's request is in slot 3 (else slot 2: a hit there, or a fill)
    // the read hit from the source register (dm_src), not dm_addr: a hit needs !dm_we, where sys_dma's dm_addr is its
    // source register, so this is the same function without sys_dma's state -> address mux in front of the tag compare
    // (rel15 #2718 1asR: est -> m_addr -> d3 -> grant -> the request registers' load enable -0.559 ns, 37 endpoints)
`ifdef FAB_DSRC_MUT
    wire [21:4] dm_qs = {dm_dst[21:5], DMA_B8 == 0 && dm_dst[4]};       // (mutant: the destination's tag)
`else
    wire [21:4] dm_qs = {dm_src[21:5], DMA_B8 == 0 && dm_src[4]};
`endif
    // (DMA_B8: the DMA lines' tag bit 4 is always 0, as dm_qs's and uq's: every write to slots 2/3 gives it 0, the
    // S_FILL tag's !d_line (cls 2/3 is mst 0) and the read-ahead's ra_q (uq_n's bit 4); so the compares leave it out
    // and the two flops go)
`ifdef FAB_TAG4_MUT
    wire d3s = DMA_RA != 0 && lb_v[3] && lb_tag[3][21:5] == dm_qs[21:5] && (DMA_B8 == 0 || lb_tag[3][4] == dm_src[4]);   // (mutant: bit 4 against the source's)
`else
    wire d3s = DMA_RA != 0 && lb_v[3] && lb_tag[3][21:5] == dm_qs[21:5] && (DMA_B8 != 0 || lb_tag[3][4] == dm_qs[4]);
`endif
    // A DMA write invalidates every matching line and never reads the
    // selected slot. Only a read needs the source comparison for slot 3.
`ifdef FAB_DMA_SLOT_MUT
    wire d3 = 1'b0;  // mutant: ignore a valid slot-3 source hit
`elsif FAB_BIT5_MUT
    wire d3 = BIT5 ? dm_src[4] : !dm_we && d3s;   // (mutant: the slot from bit 4)
`else
    wire d3 = BIT5 ? dm_src[5] : !dm_we && d3s;
`endif
    // (BIT5: each slot's compare against bits 21:6, the source's bit 5 picks the slot)
    wire dh2 = BIT5 ? lb_v[2] && lb_tag[2][21:6] == dm_qs[21:6] && !dm_src[5] : lb_v[2] && lb_tag[2][21:5] == dm_qs[21:5] && (DMA_B8 != 0 || lb_tag[2][4] == dm_qs[4]);
    wire dh3 = BIT5 ? lb_v[3] && lb_tag[3][21:6] == dm_qs[21:6] && dm_src[5] : d3s;
    logic dhb;                  // B16: the same over the four lines
    always_comb begin
        dhb = 1'b0;
        for (int c = 2; c < NS; c++) dhb |= lb_v[c] && lb_tag[c][21:7] == dm_qs[21:7] && dm_src[6:5] == 2'(c - 2);
    end
    // (B16: and no unit that writes main RAM, whose request would meet the read-ahead's on the port)
    wire dm_hit = !dm_we && dm_src[31:24] == 8'h02 && (B16 ? dhb && dm_dst[31:24] != 8'h02 : dh2 || dh3);
    // synthesis translate_off
    always_ff @(posedge clk)
        if (!rst && dm_req && !dm_we && dm_src !== dm_addr)
            $display("nds_fabric: ERROR: a DMA read's dm_src %h is not dm_addr %h at %0t", dm_src, dm_addr, $time);
    // synthesis translate_on
    logic [1:0] last;
    localparam bit A9_TURN = SN_FIRST != 0 && A7_IO != 0;
    logic sd_busy;              // the side path below is serving the sound engine
    logic ra_busy;              // DMA_RA: a read-ahead has main RAM
    // DMA_PACE: clocks since the last unit started (saturating), and the
    // whole clocks the next one waits for: DMA_PACE/8, plus one when the
    // eighths carried over (52: 6, 7, 6, 7 ...)
    localparam int PGW = DMA_PCR != 0 ? 6 : 4;
    logic [PGW-1:0] pg;
    logic [3:0] plim;
    logic [2:0] pfr;
    wire  pc_hold0 = DMA_PACE != 0 && pg < PGW'(plim);
    logic [5:0] mg;                 // DMA_PMM: clocks since the last main->main read was granted (saturating)
    wire  mm_rd = !dm_cpu && !dm_we && dm_addr[31:24] == 8'h02 && dm_dst[31:24] == 8'h02;   // (ARM9 DMA: run 35)
`ifdef FAB_PMM16_MUT
    wire  pc_hold = pc_hold0 || (DMA_PMM != 0 && mm_rd && mg < 6'(DMA_PMM));                 // (mutant: one floor)
`else
    wire  pc_hold = pc_hold0 || (DMA_PMM != 0 && mm_rd && mg < (dm_size32 ? 6'(DMA_PMM) : 6'(DMA_PMM16)));
`endif
    logic [31:0] sd_rdata, sd_own;
    // DMA_PACE gap (dm_req held off by the pace): the DMA's own CPU stays out
    wire pc_gap = dm_req && pc_hold;
    logic h9;                   // A9_WG bit 2 (below)
    wire a9_g = a9_req && !(pc_gap && !dm_cpu) && !pk && !h9;
    wire a7_g = a7_req && !(pc_gap && dm_cpu);
    wire a7_first = A7_FIRST != 0 && a7_req && a9_req && a7_addr[31:24] == 8'h02 && a9_addr[31:24] == 8'h02;
    always_comb begin
        grant = 4'd0;
        if (sd_busy) ;
        // DMA_RA: during a read-ahead only a DMA read that hits a line goes
        // (it needs the line buffer, not the main-RAM port)
        else if (ra_busy) begin if (dm_req && dm_hit) grant[0] = !pc_hold; end
        // SN_FIRST (above): sound before DMA and both CPUs
`ifdef SN_FIRST_MUT
        else if (1'b0) ;                // mutant: sound waits behind DMA again
`else
        else if (SN_FIRST != 0 && sn_req) grant[3] = 1'b1;
`endif
        else if (A7_IO != 0 && a7_req && !(dm_req && dm_cpu)) grant[2] = 1'b1;
        // DMA_PACE: the gap between units delays only the DMA and its own CPU
        // (which waits for the whole DMA on the DS, ds-rules); sound and the
        // other CPU are granted in it (#867's freezes: sound waits of 7K clk)
        else if (dm_req && !pc_hold) grant[0] = 1'b1;
        // on the DS the ARM7 has main RAM first: its back-to-back loads keep the
        // ARM9's line fills out for as long as they last (run 30: 2,887 against
        // 44.9 cycles a fill), and the ARM7 hardly slows (1 %)
        // (SN_FIRST and A7_IO take sound and the ARM7 above, and the DMA goes there too, or waits in its gap with its own
        // CPU: only the ARM9 reaches the turns, so the turn register isn't needed)
`ifdef FAB_TURN_MUT
        else if (A9_TURN) grant[1] = a9_req;                // (mutant: the parked ARM9 granted)
`else
        else if (A9_TURN) grant[1] = a9_g;
`endif
        else if (a7_first && a7_g) grant[2] = 1'b1;
        else case (last)
            2'd1:    if (a7_g) grant[2] = 1'b1; else if (sn_req) grant[3] = 1'b1; else if (a9_g) grant[1] = 1'b1;
            2'd2:    if (sn_req) grant[3] = 1'b1; else if (a9_g) grant[1] = 1'b1; else if (a7_g) grant[2] = 1'b1;
            default: if (a9_g) grant[1] = 1'b1; else if (a7_g) grant[2] = 1'b1; else if (sn_req) grant[3] = 1'b1;
        endcase
    end
    // GSEL: with nobody granted gs is any value; the ARM9 is the one left when no other is chosen
    localparam bit GS = GSEL != 0 && A9_TURN;
    wire  gs3 = !ra_busy && sn_req;
    wire  gs2 = !ra_busy && !gs3 && a7_req && !(dm_req && dm_cpu);
`ifdef FAB_GSEL_MUT
    wire  gs0 = !gs3 && !gs2 && dm_req && !pc_hold && !ra_busy;                      // (mutant: a hit during the read-ahead loads the ARM9's request)
`else
    wire  gs0 = ra_busy || (!gs3 && !gs2 && dm_req && !pc_hold);           // (pc_hold: in the gap of the ARM7's DMA the ARM9 goes)
`endif
    wire [3:0] gs = GS ? {gs3, gs2, !gs0 && !gs2 && !gs3, gs0} : grant;
`ifndef ALTERA_RESERVED_QIS
    always_ff @(posedge clk) if (!rst && GS && st == S_IDLE && grant != 4'd0 && gs !== grant) $error("nds_fabric GSEL: %b, granted %b", gs, grant);
`endif
    always_comb begin
        g_cls = grant[0] ? {1'b1, d3} : grant[1] ? 2'd0 : 2'd1;
        g_w   = grant[0] ? dm_addr[3:2] : grant[1] ? a9_addr[3:2] : grant[2] ? a7_addr[3:2] : sn_addr[3:2];
        if (B16) lb_ra = st == S_IDLE ? (grant[0] ? {1'b1, dm_src[6:5], dm_addr[4:2]} : {3'd0, g_cls[0], g_w})
                                      : (cls[1] ? {1'b1, addr[6:5], addr[4:2]} : {3'd0, cls[0], addr[3:2]});
        else if (DMA_B8 != 0) lb_ra = st == S_IDLE ? (grant[0] ? {1'b1, d3, dm_addr[4:2]} : {2'b00, g_cls[0], g_w})
                                              : (cls[1] ? {1'b1, cls[0], addr[4:2]} : {2'b00, cls[0], addr[3:2]});
        else lb_ra = st == S_IDLE ? {g_cls, g_w} : {cls, addr[3:2]};
    end

    logic done;                 // pulse in S_DONE
    wire [31:0] hw  = addr[1] ? {16'd0, rdata[31:16]} : {16'd0, rdata[15:0]};
    wire [15:0] lb_h = addr[1] ? lb_q[31:16] : lb_q[15:0];   // DMA_UALL: a 16-bit unit's half of the line word
    // DMA_FAST: the DMA unit in flight (its read first, then its write to
    // dm_dst: sys_dma holds it until the unit's ack, so it isn't copied)
    logic        u;
    logic        ura;           // DMA_RA: the unit's run continues past its quad
    wire         ugx = DMA_GX != 0 && dm_dst[27:24] == 4'h4 && dm_dst[12:9] == 4'd2;   // DMA_GX: the unit's destination is the GX FIFO or a command port
    logic        ugw;           // DMA_GX: S_GO is that unit's write (or, DMA_GX bit 1, the ARM9's)
    // DMA_GX bit 1: an ARM9 write to the GX FIFO or a command port (0x04000400-5FF) is posted the same way: S_GO hands
    // it to the engine's port (dx_valid) and the ARM9 is answered in S_DONE, without the I/O request and its io_ack
    // (#1591's kh-heavy: about 10 clocks a write before). Later ARM9 accesses to the 3D registers wait for it (gx_hold)
    wire         a9gx_a = a9_we && a9_addr[27:24] == 4'h4 && a9_addr[23:12] == 12'h000 && a9_addr[11:9] == 3'b010;
    wire         a9gx = (DMA_GX & 2) != 0 && (FQ3 != 0 ? a9_gx : a9gx_a);
`ifndef ALTERA_RESERVED_QIS
    always_ff @(posedge clk) if (!rst && FQ3 != 0 && a9_req && a9_gx !== a9gx_a) $error("nds_fabric FQ3: a9_gx %b, address %h, we %b", a9_gx, a9_addr, a9_we);
`endif
    wire         d_line = DMA_B8 != 0 && mst == 2'd0;                    // the access fills a 32-byte DMA line
    wire         f_this = d_line ? fw == addr[4:2] : fw[1:0] == addr[3:2];   // the fill's word is the access's
    wire [21:4]  uq_n = DMA_B8 != 0 ? {addr[21:5] + 17'd1, 1'b0} : addr[21:4] + 18'd1;   // the quad/line after this one
    logic        io_go2;        // the clock before was S_GO too, with this addr, be and wdata
    // (!u: a DMA_FAST unit's S_GO is its main RAM read, and a line-buffer hit reloads S_GO with the write's addr and
    // wdata; without it io_pre fired a clock after them, inside the SDC's 2-clock fabric multicycle)
    // (DMA_UALL: a unit's read of another target is an ordinary S_GO: only a main-RAM read's S_GO reloads)
    wire         u_rl = DMA_UALL != 0 ? u && tgt == T_MAIN : u;
    always_ff @(posedge clk) io_go2 <= st == S_GO && !u_rl;
    // DMA_GX: an ARM9 access to the 3D registers waits while a posted word does
    wire gx_hold = DMA_GX != 0 && !dx_idle && !cpu && !addr[12] && (addr[11:10] != 2'd0 || addr[9:5] >= 5'h19);
    // DMA_RA: the quad after the unit's source. RA_ADD1: made from the unit's own line ul: its pair's second line, or, that
    // being the unit's, the next pair (ul_p)
    logic [21:4] uq_r;
    logic [21:5] ul;
    wire  [21:6] ul_p = ul[21:6] + 16'd1;
    localparam bit RA1 = B16 && RA_ADD1 != 0;
`ifdef FAB_RA1_MUT
    wire  [21:4] uq = RA1 ? {ul[21:6], ~ul[5], 1'b0} : uq_r;               // (mutant: never the next pair)
`else
    wire  [21:4] uq = RA1 ? {ul[5] ? ul_p : ul[21:6], ~ul[5], 1'b0} : uq_r;
`endif
    // DMA_RA: the read-ahead's quad is uq. It took uq at its start and uq doesn't move while it runs: only a DMA read
    // that hits is granted then, and only the unit's own line (slot 2 + dsl, the line uq follows) can hit, so a unit's
    // handoff there sets uq to the same quad again (sys_dma: a unit reads main RAM at its source register)
`ifdef FAB_RAQ_MUT
    wire  [21:4] ra_q = uq_n;   // (mutant: the quad after the access in flight)
`else
    wire  [21:4] ra_q = uq;
`endif
    // DMA_RA: the read-ahead's state (its machine is below the sound side path)
    typedef enum logic [1:0] { RA_IDLE, RA_MAIN, RA_FILL } ra_t;
    ra_t ra_st;
    // (both DMA lines, slots 2 and 3, whichever the unit uses: the test is symmetric in dsl, so no slot muxes)
`ifdef FAB_RAHAS_MUT
    wire ra_has = (lb_v[2] && lb_tag[2] == uq) || (lb_v[3] && lb_tag[2] == uq);      // (mutant: slot 3 by slot 2's tag)
`else
    wire ra_has = BIT5 ? (uq[5] ? lb_v[3] && lb_tag[3][21:6] == uq[21:6] : lb_v[2] && lb_tag[2][21:6] == uq[21:6])
               : (lb_v[2] && lb_tag[2][21:5] == uq[21:5] && (DMA_B8 != 0 || lb_tag[2][4] == uq[4]))
               || (lb_v[3] && lb_tag[3][21:5] == uq[21:5] && (DMA_B8 != 0 || lb_tag[3][4] == uq[4]));
`endif
    // B16: the line after the unit's; or, that being the second of its pair and there, the next pair. uln: how far the run goes
    logic [1:0]  uln;
    logic        ub0, ub1;
    // (RA1: used only with uq[5] set, where the unit's line is its pair's first)
    logic [21:5] uq1;
    generate if (RA1) begin : g_uq1p assign uq1 = {ul_p, 1'b0}; end
    else begin : g_uq1a assign uq1 = {uq[21:6] + 16'd1, 1'b0}; end endgenerate
    always_comb begin
        ub0 = 1'b0; ub1 = 1'b0;
        for (int c = 2; c < NS; c++) begin
            if (!RA1) begin
                ub0 |= lb_v[c] && lb_tag[c][21:7] == uq[21:7]  && uq[6:5]  == 2'(c - 2);
                ub1 |= lb_v[c] && lb_tag[c][21:7] == uq1[21:7] && uq1[6:5] == 2'(c - 2);
            end else if (c[0]) ub0 |= !ul[5] && lb_v[c] && lb_tag[c][21:7] == ul[21:7] && ul[6] == (c > 3);     // the pair's second line
            else ub1 |= lb_v[c] && lb_tag[c][21:7] == ul_p[21:7] && ul_p[6] == (c > 3);                      // the next pair's first
        end
        if (RA1 && ul[5]) ub0 = ub1;
    end
    wire         rb_1 = uln != 2'd0 && !ub0;
    wire         rb_2 = uln[1] && ub0 && uq[5] && !ub1;       // (without uq[5] only the pacing changes: uq1 is always the next pair, its slots the pair before)
    wire  [21:5] rb_q = rb_1 ? uq[21:5] : uq1;
    wire         rb_n = rb_1 ? !uq[5] && uln[1] : uln == 2'd3;
    wire ra_start = DMA_RA != 0 && ra_st == RA_IDLE && sd_st == SD_IDLE && !(DMA_PW != 0 && pw_v) && !wg_ra && !(sn_req && sn_addr[31:24] == 8'h02)
                  && (st == S_WAIT || (st == S_GO && ugw && !dx_ready) || (st == S_IDLE && pc_gap && grant == 4'd0)
`ifdef FAB_RAW_MUT
                      || (DMA_RAW != 0 && st == S_DONE && u && tgt_q != T_MAIN)                // (mutant: the unit's read clock, never after its write)
`else
                      || (DMA_RAW != 0 && st == S_DONE && !u && tgt_q != T_MAIN)
`endif
                      || ((DMA_IOF & 4) != 0 && st == S_GO && iof_dr)
                     ) && mst == 2'd0 && (B16 ? rb_1 || rb_2 : ura && !ra_has);
`ifndef ALTERA_RESERVED_QIS
    // simulation: the lines and hits as the two adders and six compares make them (RA_ADD1 on or off), while a unit has more to read
    logic [21:5] c_u1;
    logic        c_b0, c_b1, c_uq, c_v;         // (c_v: a unit has handed its line over since the reset: u fell)
    always_comb begin
        c_u1 = {uq_r[21:6] + 16'd1, 1'b0}; c_b0 = 1'b0; c_b1 = 1'b0;
        for (int c = 2; c < NS; c++) begin
            c_b0 |= lb_v[c] && lb_tag[c][21:7] == uq_r[21:7] && uq_r[6:5] == 2'(c - 2);
            c_b1 |= lb_v[c] && lb_tag[c][21:7] == c_u1[21:7] && c_u1[6:5] == 2'(c - 2);
        end
    end
    always_ff @(posedge clk) begin c_uq <= !rst && u; c_v <= !rst && (c_v || (c_uq && !u)); end
    always_ff @(posedge clk) if (B16 && !rst && c_v && uln != 2'd0) begin
        if (uq !== uq_r || ub0 !== c_b0 || rb_2 !== (uln[1] && c_b0 && uq_r[5] && !c_b1) || (ra_start && rb_q !== (rb_1 ? uq_r[21:5] : c_u1)))
            $error("nds_fabric: read-ahead line %h (%h), there %b (%b), next pair %b, asks %h", uq, uq_r, ub0, c_b0, rb_2, rb_q);
    end
`endif
    assign ra_busy = ra_st != RA_IDLE;
    assign ra_fill = ra_st == RA_FILL;
    logic io_sent;
    logic mr_sent;
    tgt_t tgt_q;
    // DMA_IOF: a DMA unit's I/O write answered in S_WAIT (with io_ack), its GX-port write in S_GO (with dx_ready)
    wire  iof_io = (DMA_IOF & 1) != 0 && st == S_WAIT && tgt_q == T_IO && io_ack && mst == 2'd0 && we;
    wire  iof_gx = (DMA_IOF & 2) != 0 && st == S_GO && tgt == T_IO && ugw && mst == 2'd0;
`ifdef FAB_IOF4_MUT
    wire  iof_dr = tgt == T_IO && !ugw && mst == 2'd0 && we && !cpu;                          // (mutant: every register, the held ones too)
`else
    wire  iof_dr = tgt == T_IO && !ugw && mst == 2'd0 && we && !cpu && addr[11:7] == 5'd0;
`endif
    wire  iof_go = (DMA_IOF & 4) != 0 && st == S_GO && iof_dr && io_go2;                      // (its request's clock)
    // GX_REL (above): another master that would be granted, the ARM9's waits, the parked read
    logic pk;
    wire  g3_blk = addr[27:24] == 4'h4 && addr[23:12] == 12'h000 && addr[11:0] >= 12'h320;   // nds_io D_GX
    wire  g3_rf  = g3_blk && addr[11:0] >= 12'h620 && addr[11:0] < 12'h6A4;                  // the register-file reads
    wire  rel_other = (dm_req && !pc_hold) || a7_req || sn_req;
    wire  gx_wait = st == S_GO && mst == 2'd1 && tgt == T_IO && (ugw ? !dx_ready : gx_hold);
`ifdef GX_REL_MUT
    wire  pk_go = 1'b0;                         // mutant: the register-file read keeps the bus (the S_GO release stays)
`else
    wire  pk_go = GX_REL != 0 && st == S_WAIT && tgt_q == T_IO && mst == 2'd1 && !we && g3_rf && !io_ack && rel_other;
`endif
    wire  gx_rel = GX_REL != 0 && gx_wait && rel_other;
    wire  pk_hold = pk && !cpu && g3_blk;       // another access to the 3D block waits while a read is parked
    assign gx_park = pk || pk_go;
    always_ff @(posedge clk) pk <= !rst && (pk ? !gxp_done : pk_go);   // GX_REL: the parked read
    // DMA_VRP: a DMA unit's (bit 1: the ARM9's) write offered in S_GO (tgt there; tgt_q from S_WAIT on)
    wire  vrp_go = st == S_GO && ((DMA_VRP & 1) != 0 && mst == 2'd0 || (DMA_VRP & 2) != 0 && mst == 2'd1) && we && tgt == T_VRAM && !drop_w9;
    // DMA_VRP bit 2: the ARM9's VRAM read asks in S_GO too, a clock earlier. S_GO is one clock for it, so the answer (nds_vram's
    // ack is a register) still comes in S_WAIT; the block flag (vr_n8, from tgt_q) is read there only
`ifdef FAB_VRR_MUT
    wire  vrr_go = st == S_GO && (DMA_VRP & 4) != 0 && mst == 2'd1 && !we && tgt_q == T_VRAM;   // (mutant: on the access before's region)
`elsif FAB_VRR2_MUT
    wire  vrr_go = st == S_GO && (DMA_VRP & 4) != 0 && mst == 2'd1 && !we;                      // (mutant: for any region)
`else
    wire  vrr_go = st == S_GO && (DMA_VRP & 4) != 0 && mst == 2'd1 && !we && tgt == T_VRAM;
`endif
    // a block read outside main RAM: its words one by one, through S_DONE
    // (BLK_ST: bs_vr's words come on vr_rv and leave as main RAM's, on rv9; bs_po raises addr as S_RAM takes a word, so in
    // S_DONE it is the next word's and bs_l says that the one leaving is the line's last)
    wire  bs_vr   = (BLK_ST & 2) != 0 && blk && !we && tgt_q == T_VRAM;
    wire  bs_po   = (BLK_ST & 1) != 0 && blk && !we && (tgt_q == T_PAL || tgt_q == T_OAM);
    logic bs_l;
    wire  bl_word = blk && !we && tgt_q != T_MAIN && !bs_vr;
    wire  bl_more = bl_word && (bs_po ? !bs_l : addr[4:2] != 3'd7);
    wire  bs_oam  = OAM_SHARE != 0 && bs_po && st == S_DONE && !bs_l && tgt_q == T_OAM;      // the next OAM word's request
    assign oam_cre = OAM_SHARE != 0 && st == S_GO && tgt == T_OAM && !we || bs_oam;

    // the timer write the grant latches (as S_IDLE below): the ARM9 brings its
    // own one-hot (a9_tmr, decoded where its write buffer is pushed: only the
    // write buffer's drain writes I/O), so its address mux never reaches
    // io_tmr_oh (#618/#649/#681: arm9_mem st -> io_tmr_oh, -1.689 ns); the
    // other masters are decoded here from their request
    logic [31:0] g_addr;
    logic        g_we, g_cpu;
    always_comb begin
        if (grant[0]) begin
            g_we = dm_we; g_cpu = dm_cpu; g_addr = dm_size32 ? {dm_addr[31:2], 2'b00} : {dm_addr[31:1], 1'b0};
        end else if (grant[2]) begin
            g_we = a7_we; g_cpu = 1'b1; g_addr = a7_addr;
        end else begin
            g_we = sn_we; g_cpu = 1'b1; g_addr = {sn_addr[31:2], 2'b00};
        end
    end
    wire [7:0] g_tmr = grant[1] ? {4'd0, a9_tmr}
                     : (g_we && g_addr[31:12] == 20'h04000 && g_addr[11:4] == 8'h10) ? 8'd1 << {g_cpu, g_addr[3:2]} : 8'd0;


    logic [7:0] tmr_p;                 // (the grant's decode, a clock before the I/O request's clock)
    always_ff @(posedge clk) begin
        io_tmr_oh <= tmr_p;
        tmr_p <= 8'd0;
        if (rst) begin
            st <= S_IDLE;
            last <= 2'd0;
            lb_v <= '0; uln <= 2'd0;
            io_sent <= 1'b0;
            u <= 1'b0;
            ugw <= 1'b0;
            dsl <= 1'b0;
            ura <= 1'b0;
        end else case (st)
            S_IDLE: begin if (GS) ugw <= gs[1] && a9gx;       // (read only in S_GO)
              if (|grant) begin
                st <= S_GO;
                tmr_p <= g_tmr;
                if (!grant[0]) last <= grant[1] ? 2'd1 : grant[2] ? 2'd2 : 2'd3;
                if (!grant[1]) blk <= 1'b0;
                u <= DMA_FAST != 0 && grant[0] && dm_unit; 
                if (grant[0]) begin dsl <= d3; ura <= DMA_RA != 0 && dm_unit && dm_more; uln <= B16 && dm_unit ? dm_ln : 2'd0; end
                if (!GS) ugw <= 1'b0;
                if (gs[0]) begin
                    mst <= 2'd0; cpu <= dm_cpu; we <= dm_we;
                    addr <= dm_size32 ? {dm_addr[31:2], 2'b00} : {dm_addr[31:1], 1'b0};
                    be <= dm_size32 ? 4'hF : dm_addr[1] ? 4'b1100 : 4'b0011;
                    wdata <= dm_size32 ? dm_wdata : {dm_wdata[15:0], dm_wdata[15:0]};
                end else if (gs[1]) begin
                    mst <= 2'd1; cpu <= 1'b0; we <= a9_we; addr <= a9_addr; be <= a9_be; wdata <= a9_wdata;
                    if (!GS) ugw <= a9gx;
                    blk <= MR_BLOCK != 0 && a9_n8;
`ifdef FAB_CWF_MUT
                    if (MR_BLOCK != 0 && a9_n8) begin addr[4:0] <= {3'd0, 2'b00}; be <= 4'hF; end   // (mutant: a line from its word 0)
`else
                    if (MR_BLOCK != 0 && a9_n8) begin addr[4:0] <= {A9_CWF != 0 && !a9_we ? a9_addr[4:2] : 3'd0, 2'b00}; be <= 4'hF; end
`endif
                end else if (gs[2]) begin
                    mst <= 2'd2; cpu <= 1'b1; we <= a7_we; addr <= a7_addr; be <= a7_be; wdata <= a7_wdata;
                end else begin
                    mst <= 2'd3; cpu <= 1'b1; we <= sn_we; addr <= {sn_addr[31:2], 2'b00}; be <= 4'hF; wdata <= sn_wdata;
                end
              end
            end
            S_GO: begin
                tgt_q <= tgt;   // (held while waiting for port B)
                if (UG && u_go) addr <= dm_dst;
                if (UA && u_go) begin
                    uq_r <= uq_n; ul <= addr[21:5]; we <= 1'b1; ugw <= ugx; u <= 1'b0;
`ifdef FAB_UGA_MUT
                    be <= 4'hF;                                                                    // (mutant: a halfword unit writes a word)
`else
                    be <= DMA_UALL == 0 || dm_size32 ? 4'hF : dm_dst[1] ? 4'b1100 : 4'b0011;
`endif
                    wdata <= DMA_UALL == 0 || dm_size32 ? lb_q : {lb_h, lb_h};
                end
                if (gx_rel) st <= S_IDLE;  // GX_REL: the bus to the master asking; the ARM9 is granted again later
                else unique case (tgt)
                    T_MAIN: if (wg_take) begin                    // DMA_WG: into the buffer (also while a line goes out)
                        for (int c = 0; c < NS; c++) if (t_eq[c]) lb_v[c] <= 1'b0;
                        st <= S_DONE;
                    end else if (DMA_PW != 0 && pw_v || wg_wait || ua_wait) ;   // after the posted word; DMA_WG: after the line gathered
                    else if (pw_take) begin
                        for (int c = 0; c < NS; c++) if (t_eq[c]) lb_v[c] <= 1'b0;
                        st <= S_DONE;
                    end else begin
                        if (blk) begin
                            // both 16-byte halves leave the line buffers
                            if (A9_BW != 0 && we) for (int c = 0; c < NS; c++) if (t_eq5[c]) lb_v[c] <= 1'b0;
                            if (A9_BW != 0) bk <= 3'd0;
                            st <= S_MAIN;
                        end else if (we) begin
                            for (int c = 0; c < NS; c++) if (t_eq[c]) lb_v[c] <= 1'b0;
                            st <= S_MAIN;
                        end else if (lb_hit) begin
                            st <= S_DONE;                   // (rdata: rd_ld below)
                            if (UA && u) st <= S_GO;        // (its registers: u_go, above)
                            else if (u) begin   // DMA_FAST: the unit's write, with the word just read (DMA_UALL: or its half)
                                uq_r <= uq_n; ul <= addr[21:5]; if (!UG) addr <= dm_dst; we <= 1'b1; ugw <= ugx; u <= 1'b0; st <= S_GO;
                                be <= DMA_UALL == 0 || dm_size32 ? 4'hF : dm_dst[1] ? 4'b1100 : 4'b0011;
`ifdef FAB_UALL_HALF_MUT
                                wdata <= DMA_UALL == 0 || dm_size32 ? lb_q : {lb_q[15:0], lb_q[15:0]};   // (mutant: the low half)
`else
                                wdata <= DMA_UALL == 0 || dm_size32 ? lb_q : {lb_h, lb_h};
`endif
                            end
                        end else begin
                            lb_v[ci] <= 1'b0;
                            st <= S_MAIN;
                        end
                    end
                    T_SWRAM, T_WRAM7: st <= drop_w9 ? S_DONE : S_FR;
                    T_BIOS7, T_BIOS9: st <= we ? S_DONE : S_FR;
                    T_BOOT: if (BOOT_SRAM != 0 || addr[14]) st <= we && !bt_w ? S_DONE : S_FR;
                            else if (!pb_busy) st <= S_RAM;
                    T_PAL: st <= PO_WD != 0 && we ? S_DONE : S_RAM;
                    T_OAM: if (OAM_SHARE == 0 || we || oam_cgnt) st <= PO_WD != 0 && we ? S_DONE : S_RAM;
                    T_IO: if (ugw) begin if (dx_ready) st <= iof_gx ? S_IDLE : S_DONE; end     // DMA_GX: posted
                          else if (iof_go) st <= ss_fr ? S_FR : S_IDLE;
                          else if (!gx_hold && !pk_hold && io_go2) st <= S_WAIT;
`ifdef FAB_VRP_MUT
                    T_VRAM: st <= drop_w9 ? S_DONE : (vrp_go && vr_wack) ? S_IDLE : S_WAIT;   // (mutant: past S_DONE: a unit's write and its handoff lost)
`else
                    T_VRAM: st <= drop_w9 ? S_DONE : (vrp_go && vr_wack) ? S_DONE : S_WAIT;
`endif
                    // the empty slot reads all ones, whichever CPU EXMEMCNT gives it (docs/ds-rules.md)
                    T_GBA: if (GBA_SLOT != 0 && gb_on && cpu == gb_own7) st <= S_WAIT;
                           else st <= S_DONE;              // (rdata: rd_ld below; zeros to the other CPU, ones when empty)
                    default: st <= S_DONE;
                endcase
            end
            S_RAM: begin
                st <= S_DONE;
                if (bs_po) begin bs_l <= addr[4:2] == 3'd7; addr[4:2] <= addr[4:2] + 3'd1; end
            end
            S_MAIN: begin
                if (A9_BW != 0 && blk && we && mr_wnext) bk <= bk + 3'd1;
                if (mr_ack) begin
                    if (we) st <= S_DONE;
                    else st <= S_FILL;                 // (fw cleared below)
                end
            end
            S_FILL: if (mr_rvalid && blk) begin
                if (fw == 3'd7) st <= S_DONE;
            end else if (mr_rvalid) begin
                if (d_line ? fw == 3'd7 : fw[1:0] == 2'd3) begin
                    lb_v[ci] <= 1'b1; lb_tag[ci] <= {addr[21:5], !d_line && addr[4]};
                    st <= S_DONE;
                    if (u && (DMA_UALL == 0 || dm_size32)) begin   // DMA_FAST: the unit's write (its word may be this beat)
                        uq_r <= uq_n; ul <= addr[21:5]; addr <= dm_dst; we <= 1'b1; be <= 4'hF; ugw <= ugx; u <= 1'b0; st <= S_GO;
                        wdata <= f_this ? mr_rdata : rdata;
                    end
                end
            end
            S_WAIT: begin
                if (tgt_q == T_IO) begin
                    if (pk_go) st <= S_IDLE;       // GX_REL: parked; nds_io answers it on gxp_done
                    else if (io_ack) st <= !iof_io ? S_DONE : ss_fr ? S_FR : S_IDLE;
                end else if (GBA_SLOT != 0 && tgt_q == T_GBA) begin
                    if (gb_ack) st <= S_DONE;      // (rdata: on gb_dv, rd_ld below)
                end else if (vr_ack) st <= S_DONE;
            end
            S_FR: if (fr_done) st <= tgt_q == T_IO ? S_IDLE : S_DONE;
            default:                         // S_DONE
                if (DMA_UALL != 0 && u) begin
                    // DMA_UALL: the unit's write, with the word or half just read (no ack for the read)
                    uq_r <= uq_n; ul <= addr[21:5]; we <= 1'b1; ugw <= ugx; u <= 1'b0; st <= S_GO;
                    addr <= dm_dst;
                    be <= dm_size32 ? 4'hF : dm_dst[1] ? 4'b1100 : 4'b0011;
`ifdef FAB_UALL_HALF_MUT
                    wdata <= dm_size32 ? rdata : {rdata[15:0], rdata[15:0]};   // (mutant: the low half)
`else
                    wdata <= dm_size32 ? rdata : {hw[15:0], hw[15:0]};
`endif
                end
`ifdef FAB_BSOAM_MUT
                else if (bs_po && bl_more) st <= S_RAM;                                     // (mutant: the OAM word taken without its grant)
`else
                else if (bs_po && bl_more) st <= bs_oam && !oam_cgnt ? S_GO : S_RAM;        // (no grant yet: S_GO waits for it)
`endif
                else if (bl_more) begin addr[4:2] <= addr[4:2] + 3'd1; st <= S_GO; end
                else st <= ss_fr ? S_FR : S_IDLE;
        endcase
        // DMA_RA: the read-ahead's line is invalid while it fills, then valid
        if (B16) begin
            if (ra_start) begin
                raq <= rb_q; ran16 <= rb_n; ra_h <= 1'b0;
                lb_v[3'd2 + {1'b0, rb_q[6:5]}] <= 1'b0;
                if (rb_n) lb_v[3'd2 + {1'b0, rb_q[6], 1'b1}] <= 1'b0;
            end
            if (ra_fill && mr_rvalid && fw == 3'd7) begin
                ra_h <= 1'b1;
                lb_v[3'd2 + {1'b0, ra_s}] <= 1'b1; lb_tag[3'd2 + {1'b0, ra_s}] <= {raq[21:7], ra_s, 1'b0};
`ifdef FAB_B16_HALF_MUT
                if (ran16) begin lb_v[3'd2 + {1'b0, raq[6], 1'b1}] <= 1'b1; lb_tag[3'd2 + {1'b0, raq[6], 1'b1}] <= {raq[21:6], 2'b10}; end   // (mutant: the second line valid with the first)
`endif
            end
        end else begin
        if (ra_start) lb_v[{1'b1, BIT5 ? ra_q[5] : !dsl}] <= 1'b0;
        if (ra_fill && mr_rvalid && fw == (DMA_B8 != 0 ? 3'd7 : 3'd3)) begin lb_v[{1'b1, ra_sl}] <= 1'b1; lb_tag[{1'b1, ra_sl}] <= ra_q; end
        end
        // the sound side path's writes leave no stale line behind: they drop
        // every line (sound writes main RAM only for capture; a dropped line
        // is refilled, so data is unchanged, and four tag compares go)
        if (sd_st == SD_MAIN && mr_ack && sn_we)
            for (int c = 0; c < NS; c++) if (t_eq[c]) lb_v[c] <= 1'b0;
        // a write elsewhere to a line being filled leaves it invalid
        if (st == S_FILL && mr_rvalid && fw[1:0] == 2'd3) begin
            // (main RAM writes are serialised through this machine, so none
            // can land during a fill)
        end
    end

    // ---------------------------------------------------------------- the read data
    // One register, loaded in the clocks rd_ld names (the state machine's own conditions) from an AND-OR of the
    // sources. A source's gate only has to tell the loads apart: it is 1 in its own load's clock and 0 in every other
    // load's, and free in the clocks rdata keeps its word. So each gate is a state and at most one target compare,
    // where a mux in the state machine carried each load's whole condition into every bit (RDOR 0: the mux)
    wire  rd_go   = st == S_GO && !gx_rel;
    wire  rd_ld   = !rst && ((rd_go && tgt == T_MAIN && !(DMA_PW != 0 && pw_v) && !pw_take && !wg_wait && !ua_wait && !blk && !we && lb_hit)
                          || (rd_go && tgt == T_GBA && !(GBA_SLOT != 0 && gb_on && cpu == gb_own7))
                          || (rd_go && tgt == T_NONE)
                          || st == S_RAM
                          || (st == S_FILL && mr_rvalid && (blk || f_this))
                          || (st == S_WAIT && tgt_q == T_IO && !pk_go && io_ack)
                          || (st == S_WAIT && tgt_q != T_IO && (GBA_SLOT != 0 && tgt_q == T_GBA ? gb_dv : vr_ack || (bs_vr && vr_rv)))
                          || (st == S_FR && fr_done));
`ifdef FAB_RDOR_MUT
    wire  rd_gmr  = st == S_FILL || st == S_FR;                             // (mutant: main RAM's word in the WRAM/BIOS load too)
`else
    wire  rd_gmr  = st == S_FILL;
`endif
    wire  rd_gvr  = st == S_WAIT && tgt_q != T_IO && !(GBA_SLOT != 0 && tgt_q == T_GBA && gb_rom);
    wire [31:0] rd_n, rd_old;
    assign rd_old    = (lb_q      & {32{st == S_GO && tgt == T_MAIN}})
`ifdef FAB_RDOR_GBA_MUT
                     |              {32{st == S_GO && tgt == T_GBA}}                          // (mutant: the other CPU reads ones)
`else
                     |              {32{st == S_GO && tgt == T_GBA && !(GBA_SLOT != 0 && gb_on)}}
`endif
                     | (boot_q    & {32{st == S_RAM && tgt_q == T_BOOT}})
                     | (pal_q     & {32{st == S_RAM && tgt_q == T_PAL}})
                     | (oam_q     & {32{st == S_RAM && tgt_q != T_BOOT && tgt_q != T_PAL}})
                     | (mr_rdata  & {32{rd_gmr}})
                     | (io_rdata  & {32{st == S_WAIT && tgt_q == T_IO}})
                     | (vr_rdata  & {32{rd_gvr}})
                     | (gb_rdata  & {32{GBA_SLOT != 0 && st == S_WAIT && tgt_q == T_GBA && gb_rom}})
                     | (fx_rdata  & {32{st == S_FR}});
    generate if (RDZ) begin : g_rdz
        wire        g_one = st == S_GO && tgt == T_GBA && !(GBA_SLOT != 0 && gb_on);
        wire        g_gb  = GBA_SLOT != 0 && st == S_WAIT && tgt_q == T_GBA && gb_rom;
`ifdef FAB_RDZ_MUT
        wire  [1:0] g_vr  = {2{rd_gvr || wf_vr[0]}};                            // (mutant: a WiFi word's upper half with the lower's select)
`else
        wire  [1:0] g_vr  = {2{rd_gvr}} | wf_vr;
`endif
        (* keep = 1 *) wire [31:0] k_ram, k_mem, k_vr;                           // palette and OAM; line, main RAM, WRAM/BIOS; VRAM, GBA slot, 3D engine
        (* keep = 1 *) wire [15:0] k_lo;
        assign k_ram = (pal_q & {32{st == S_RAM && tgt_q == T_PAL}}) | (oam_q & {32{st == S_RAM && tgt_q != T_BOOT && tgt_q != T_PAL}})
                     | (boot_q & {32{BOOT_SRAM == 0 && st == S_RAM && tgt_q == T_BOOT}});
        assign k_mem = (lb_q & {32{st == S_GO && tgt == T_MAIN}}) | (mr_rdata & {32{rd_gmr}}) | (fx_rdata & {32{st == S_FR}});
        assign k_vr  = (vr_rdata & {{16{g_vr[1]}}, {16{g_vr[0]}}}) | (gb_rdata & {32{g_gb}}) | (gxp_rdata & {32{gx_on}});
        assign k_lo  = io_rdlo | {16{g_one}};
        assign rd_n  = io_rdata | k_ram | k_mem | k_vr | {{16{g_one}}, k_lo};
    end else begin : g_nrdz
        assign rd_n  = rd_old;
    end endgenerate
    always_ff @(posedge clk) if (rd_ld) rdata <= rd_n;
`ifndef ALTERA_RESERVED_QIS
    // RDZ's contract: no I/O word in any other load
    always_ff @(posedge clk) if (RDZ && !rst && rd_ld && !(st == S_WAIT && tgt_q == T_IO) && (io_rdata != 32'd0 || io_rdlo != 16'd0 || wf_vr != 2'd0 || gx_on))
        $error("nds_fabric RDZ: an I/O word (%08x, %04x, WiFi %b, 3D %b) in a load of another source (st %0d, address %08x)", io_rdata, io_rdlo, wf_vr, gx_on, st, addr);
    always_ff @(posedge clk) if (RDZ && !rst && rd_ld && !(st == S_WAIT && tgt_q == T_IO) && rd_n !== rd_old)
        $error("nds_fabric RDZ: the read word %08x, not %08x (st %0d, address %08x)", rd_n, rd_old, st, addr);
`endif

    // ---------------------------------------------------------------- sound side path
    // While the machine waits for an I/O or VRAM answer, the sound engine's
    // request to main RAM is served on the idle main-RAM port. (A CPU write
    // to VRAM can wait behind the 2D engine for hundreds of microseconds:
    // #107's log showed 457 late sound steps and a 300 us memory wait in
    // KH's movie, heard as an occasional buzz.) A CPU access to a
    // sound register waits for the engine, and the engine answers registers
    // only between channels, which can need its memory access: without this
    // the two waited for each other (NSMB in the SOUND build, frame 85).
    // Requests elsewhere (WRAM) still wait for the machine.
    // (also while a posted GX word waits for the geometry engine: DMA_GX's
    // backpressure held sound out for up to 6.9K clk in mkds-race)
    wire sd_start = sd_st == SD_IDLE && !ra_busy && !(DMA_PW != 0 && pw_v) && !wg_sn && (st == S_WAIT || (st == S_GO && ugw && !dx_ready))
                  && sn_req && sn_addr[31:24] == 8'h02;
    assign sd_busy = sd_st != SD_IDLE;
    always_ff @(posedge clk) begin
        if (rst) sd_st <= SD_IDLE;
        else case (sd_st)
            SD_IDLE: if (sd_start) sd_st <= SD_MAIN;
            SD_MAIN: if (mr_ack) begin
                if (sn_we) sd_st <= SD_ACK;
                else sd_st <= SD_FILL;              // (fw cleared below)
            end
            SD_FILL: if (mr_rvalid) begin
                if (fw[1:0] == sn_addr[3:2]) sd_own <= mr_rdata;
                if (fw[1:0] == 2'd3) sd_st <= SD_ACK;
            end
            default: sd_st <= SD_IDLE;      // SD_ACK
        endcase
    end
    wire sd_on = sd_st == SD_MAIN || sd_st == SD_FILL;
    // fw counts the beats of the machine's fill (S_FILL), of the sound side path's (SD_FILL) and of the DMA
    // read-ahead's (RA_FILL): never two at once. The side path and the read-ahead start only while the machine waits
    // in S_WAIT (or S_GO on a posted GX word) and exclude each other; from there the machine reaches S_MAIN only
    // through a grant: none while the side path is busy, and during a read-ahead only a DMA read that hits a line,
    // which its S_GO answers from the line (sys_dma's read address is its source register, the hit test's). Each
    // fill clears it when its read is acked (S_MAIN / SD_MAIN / RA_MAIN); outside a fill nothing reads it (one
    // counter: sd_fw, ra_fw and their adders go)
    always_ff @(posedge clk)
`ifdef FAB_FWSD_MUT
        if (st == S_MAIN && mr_ack && !we || ra_st == RA_MAIN && mr_ack) fw <= 3'd0;   // (mutant: the side path's fill not cleared)
`elsif FAB_FWRA_MUT
        if (st == S_MAIN && mr_ack && !we || sd_st == SD_MAIN && mr_ack && !sn_we) fw <= 3'd0;   // (mutant: the read-ahead's fill not cleared)
`else
        if (mr_ack && (st == S_MAIN && !we || sd_st == SD_MAIN && !sn_we || ra_st == RA_MAIN)) fw <= 3'd0;
`endif
        else if (mr_rvalid && (st == S_FILL || sd_st == SD_FILL || ra_st == RA_FILL)) fw <= fw + 3'd1;

    // ---------------------------------------------------------------- DMA read-ahead (DMA_RA)
    // While a DMA unit's write waits for its target (I/O, the GX FIFO, VRAM),
    // the next source quad is read into the DMA line the unit isn't using, on
    // the idle main-RAM port; the next unit then hits it. Grants wait while it
    // runs (as for the sound side path), so no main-RAM write can pass it; the
    // sound side path goes first and doesn't start during it.
    always_ff @(posedge clk) begin
        if (rst) ra_st <= RA_IDLE;
        else case (ra_st)
            RA_IDLE: if (ra_start) begin
                ra_st <= RA_MAIN;
            end
            RA_MAIN: if (mr_ack) ra_st <= RA_FILL;  // (fw cleared above)
            default: if (mr_rvalid) begin           // RA_FILL
                if (fw == (DMA_B8 != 0 ? 3'd7 : 3'd3) && !(B16 && ran16 && !ra_h)) ra_st <= RA_IDLE;
            end
        endcase
    end
    wire ra_on = ra_st == RA_MAIN || ra_st == RA_FILL;

    // ---------------------------------------------------------------- DMA posted main-RAM write (DMA_PW)
    logic        pw_v;          // a posted word waits for (or is on) the main-RAM port
    logic [21:2] pw_a;
    logic [3:0]  pw_be;
    logic [31:0] pw_d, pw_own;
    // DMA_WG: gn halfwords of line gt are gathered in half gb of the buffer; pw_n more words of the line going out (pw_b8:
    // as one block) come from the other half
    logic        gb, pw_b8, pw_g;
    logic [4:0]  gn;
    logic [21:5] gt;
    logic [3:0]  gi;            // clocks without a unit gathered
    logic [2:0]  pw_n;
    logic        pw_hl;         // the last word: only its low half
    localparam bit WGX = DMA_WG != 0 || A9_WG != 0;
    localparam bit W4  = (A9_WG & 2) != 0;
    localparam bit PWLX = PWL && DMA_WG != 0;
    logic        ghi;            // W4: the gather began at the line's middle
    logic        pw_w4, pw_hf;  // W4: the block going out has 4 words; its half of the line
    logic        pw_mo;         // W4: words after the 4-word block, one by one
    // DMA_UALL: the unit's read waited in S_WAIT (VRAM, I/O), where the sound side path or a read-ahead may have taken main RAM:
    // its write there waits for them (else it took their ack for its own and was lost: dma_engine WGTEST, 2026-12-22)
`ifdef FAB_UALL_SD_MUT
    wire  ua_wait = 1'b0;                                         // (mutant: the write goes into the other's request)
`else
    wire  ua_wait = DMA_UALL != 0 && st == S_GO && tgt == T_MAIN && (sd_st != SD_IDLE || ra_st != RA_IDLE) && (we || !lb_hit);
`endif
`ifdef FAB_A9WG_BE_MUT
    wire  gd9    = A9_WG != 0 && mst == 2'd1;                     // (mutant: byte and halfword stores gathered as words)
`else
    wire  gd9    = A9_WG != 0 && mst == 2'd1 && be == 4'hF;
`endif
    wire  gd     = WGX && st == S_GO && tgt == T_MAIN && we && !blk && !gx_rel && (DMA_WG != 0 && mst == 2'd0 || gd9);
    wire  g_nx   = gn != 5'd0 && addr[21:1] == {gt, gn[3:0]} && !(gn[0] && be == 4'hF);
    wire  g_sa   = addr[3:1] == 3'd0 && (W4 || !addr[4]);        // a gather can start here
    wire  g_st   = gn == 5'd0 && g_sa;
    wire  g_end  = addr[4:2] == 3'd7 && be[3];                    // the unit ends its line
    // (not during a read-ahead: it could be reading this line)
    wire  wg_take = gd && (g_nx || g_st) && sd_st == SD_IDLE && ra_st == RA_IDLE && !(g_end && pw_v);
`ifdef FAB_WG_TAG_MUT
    wire  g_hit  = 1'b0;                                          // (mutant: an access to the gathered line doesn't wait)
`else
    wire  g_hit  = addr[21:5] == gt;
`endif
    wire  wg_wait = WGX && gn != 5'd0 && st == S_GO && tgt == T_MAIN && (gd && (mst == 2'd0 || g_sa) || g_hit);   // (gd: not the next unit)
    // UGO: a unit's main-RAM read that hits (S_GO's lb_hit with u). u: a DMA read (never a block, never pw_take, never the ARM9's gx_rel)
    localparam bit UG = UGO != 0 && B16, UA = UGA != 0 && UG;
    logic u_hit;
    always_comb begin
        u_hit = 1'b0;
        for (int c = 2; c < NS; c++)
`ifdef FAB_FQ3_MUT
            if (FQ3 != 0) u_hit |= lb_v[c] && lb_tag[c][21:7] == addr[21:7];                              // (mutant: any of the four lines)
`else
            if (FQ3 != 0) u_hit |= lb_v[c] && lb_tag[c][21:7] == addr[21:7] && addr[6:5] == 2'(c - 2);    // (B16, as UG)
`endif
            else u_hit |= lb_v[c] && t_eq5[c];
    end
`ifdef FAB_UGO_MUT
    wire  u_go = u && !we && tgt == T_MAIN && u_hit;                                       // (mutant: past the posted word)
`else
    wire  u_go = u && !we && tgt == T_MAIN && !(DMA_PW != 0 && pw_v) && !(WGX && gn != 5'd0 && g_hit) && u_hit;   // (g_hit: DMA_WG's gathered line, wg_wait)
`endif
`ifndef ALTERA_RESERVED_QIS
    always_ff @(posedge clk) if (!rst && UG && st == S_GO && u_go !== (u && !gx_rel && tgt == T_MAIN && !(DMA_PW != 0 && pw_v) && !pw_take && !wg_wait && !ua_wait && !blk && !we && lb_hit))
        $error("nds_fabric UGO: %b (addr %h, mst %0d, we %b, blk %b)", u_go, addr, mst, we, blk);
`endif
`ifdef FAB_WG_RA_MUT
    wire  wg_ra  = 1'b0;                                          // (mutant: the read-ahead reads the gathered line)
`else
    wire  wg_ra  = WGX && gn != 5'd0 && (B16 ? rb_q[21:6] == gt[21:6] : ra_q[21:5] == gt);
`endif
`ifdef FAB_WG_SN_MUT
    wire  wg_sn  = 1'b0;                                          // (mutant: the side path passes the gathered line)
`else
    wire  wg_sn  = WGX && gn != 5'd0;                     // (the side path: not while anything is gathered)
`endif
    // A9_WG bit 2: h9c clocks since the ARM9 began the line, h9 its last word is in and the line's 46 clocks are not over
    // (43: h9 falls a clock later, and the grant a clock after that takes the next line's first word 46 after this one's)
    logic [5:0] h9c;
    logic       h9l;
    generate if ((A9_WG & 4) != 0) begin : g_h9
        always_ff @(posedge clk) begin
            if (rst) begin h9 <= 1'b0; h9l <= 1'b0; h9c <= '0; end
            else begin
                if (wg_take && gn == 5'd0) begin h9c <= 6'd0; h9l <= gd9 && !addr[4]; end
                else if (h9c != 6'd63) h9c <= h9c + 6'd1;
`ifdef FAB_A9H_MUT
                h9 <= wg_take && g_end && gd9 && h9l || h9;                                              // (mutant: never let go)
`else
                h9 <= (wg_take && g_end && gd9 && h9l || h9) && h9c < 6'd43;
`endif
            end
        end
    end else begin : g_h90
        assign h9 = 1'b0, h9l = 1'b0, h9c = '0;
    end endgenerate
    wire  g_free = !pw_v && sd_st == SD_IDLE && ra_st == RA_IDLE;
    wire  g_part = g_free && gn != 5'd0 && (wg_wait && !wg_take || (st == S_IDLE || st == S_WAIT || st == S_GO && tgt != T_MAIN) && !ra_start && !sd_start
                                            && (gi == 4'd15 || st != S_IDLE && sn_req));
    wire  g_full = wg_take && g_end;
    wire  g_lo   = W4 && !ghi && gn[3];                            // a part: its first four words are there
    (* ramstyle = "MLAB, no_rw_check" *) logic [15:0] wg_h [16];
    (* ramstyle = "MLAB, no_rw_check" *) logic [15:0] wg_l [16];
    always_ff @(posedge clk) if (wg_take) begin
        if (be[3]) wg_h[{gb, addr[4:2]}] <= wdata[31:16];
        if (be[0]) wg_l[{gb, addr[4:2]}] <= wdata[15:0];
    end
    always_ff @(posedge clk) begin
        if (rst || !WGX) begin gn <= 5'd0; gb <= 1'b0; gi <= 4'd0; gt <= '0; ghi <= 1'b0; end
        else begin
            if (wg_take) begin gt <= addr[21:5]; gn <= g_end ? 5'd0 : {1'b0, addr[4:2], 1'b0} + (be[3] ? 5'd2 : 5'd1); end
            else if (g_part) gn <= 5'd0;
            if (wg_take && gn == 5'd0) ghi <= W4 && addr[4];
            if (g_full || g_part) gb <= !gb;
            gi <= wg_take || gn == 5'd0 ? 4'd0 : gi == 4'd15 ? gi : gi + 4'd1;
        end
    end
    wire pw_take = DMA_PW != 0 && !wg_take && !wg_wait && st == S_GO && tgt == T_MAIN && mst == 2'd0 && we && !blk && !pw_v
                 && sd_st == SD_IDLE && ra_st == RA_IDLE;
    wire pw_on = pw_v && sd_st == SD_IDLE && ra_st == RA_IDLE;
    always_ff @(posedge clk) begin
        if (rst) begin pw_v <= 1'b0; pw_g <= 1'b0; pw_b8 <= 1'b0; pw_mo <= 1'b0; end
        else if (pw_take) begin
            pw_v <= 1'b1; pw_b8 <= 1'b0;
            if (!PWLX) begin pw_a <= addr[21:2]; pw_be <= be; pw_own <= wdata; pw_g <= 1'b0; end
        end
        else if (WGX && (g_full || g_part)) begin
            pw_v <= 1'b1; pw_b8 <= g_full || g_lo; pw_mo <= !g_full && g_lo && gn[2:0] != 3'd0;
            if (!PWLX) begin pw_a <= {g_full ? addr[21:5] : gt, ghi, 2'd0}; pw_g <= 1'b1; end
        end
        else if (WGX && pw_g && pw_b8 && pw_on && mr_wnext) pw_a[4:2] <= pw_a[4:2] + 3'd1;     // (the block's address: pw_m below)
        else if (pw_on && mr_ack) begin
            if (WGX && pw_g && !pw_b8 && pw_a[4:2] != pw_n) pw_a[4:2] <= pw_a[4:2] + 3'd1;
            else pw_v <= 1'b0;
        end
`ifdef FAB_PWA_MUT
        if (PWLX && !pw_v) begin pw_a <= gn > 5'd1 ? {gt, ghi, 2'd0} : addr[21:2]; pw_g <= gn != 5'd0; pw_be <= be; pw_own <= wdata; end   // (mutant: one halfword gathered goes to the address on the bus)
`else
        if (PWLX && !pw_v) begin pw_a <= gn != 5'd0 ? {gt, ghi, 2'd0} : addr[21:2]; pw_g <= gn != 5'd0; pw_be <= be; pw_own <= wdata; end
`endif
        if (WGX && pw_b8 && pw_on && mr_ack) begin pw_v <= W4 && pw_mo; if (W4 && pw_mo) begin pw_b8 <= 1'b0; pw_mo <= 1'b0; end end   // (pw_mo: pw_a stands at word 4)
    end
    // which words of the gathered line go: read only while it waits or goes out (pw_v), and it is posted only while nothing does. So they load
    // in every clock without a posted word, and the late g_part (lb_tag -> rb_q -> wg_ra -> ra_start) isn't their enable (#4510 1asR: pw_hf -0.323 ns)
`ifdef FAB_PWL_MUT
    always_ff @(posedge clk) if (WGX) begin                                                    // (mutant: they go on loading while the line goes out)
`else
    always_ff @(posedge clk) if (WGX && !pw_v) begin
`endif
        pw_w4 <= W4 && (ghi || !g_full); pw_hf <= ghi; pw_n <= gn[3:1] - 3'(!gn[0]); pw_hl <= gn[0];
    end
`ifndef ALTERA_RESERVED_QIS
    // PWL: what the four registers would hold without it, wherever they are read
    logic [21:2] c_pa; logic [3:0] c_pbe; logic [31:0] c_pd; logic c_pg;
    always_ff @(posedge clk) begin
        if (rst) c_pg <= 1'b0;
        else if (pw_take) begin c_pa <= addr[21:2]; c_pbe <= be; c_pd <= wdata; c_pg <= 1'b0; end
        else if (WGX && (g_full || g_part)) begin c_pa <= {g_full ? addr[21:5] : gt, ghi, 2'd0}; c_pg <= 1'b1; end
        else if (WGX && c_pg && pw_b8 && pw_on && mr_wnext || pw_on && mr_ack && WGX && c_pg && !pw_b8 && c_pa[4:2] != pw_n) c_pa[4:2] <= c_pa[4:2] + 3'd1;
    end
    wire pwl_ok = !pw_v || pw_a == c_pa && pw_g == c_pg && (pw_g || pw_be == c_pbe && pw_own == c_pd);
`ifdef FAB_PWL_PROOF
    always_comb assert (!PWLX || pwl_ok);                                  // (sim/ds/dma_engine/pwl.sh, by induction)
`endif
    always_ff @(posedge clk) if (PWLX && !rst && !pwl_ok) $error("nds_fabric PWL: posted word at %h (%h), gathered %b (%b)", pw_a, c_pa, pw_g, c_pg);
`endif
    wire [31:0] wg_q  = {wg_h[{!gb, pw_a[4:2]}], wg_l[{!gb, pw_a[4:2]}]};
    wire [31:0] pw_dm = WGX && pw_g ? wg_q : pw_d;
`ifdef FAB_WG_HALF_MUT
    wire [3:0]  pw_bm = WGX && pw_g ? 4'hF : pw_be;                                        // (mutant: the last half's neighbor written)
`else
    wire [3:0]  pw_bm = WGX && pw_g ? (!pw_b8 && pw_hl && pw_a[4:2] == pw_n ? 4'b0011 : 4'hF) : pw_be;
`endif
`ifndef ALTERA_RESERVED_QIS
    always @(posedge clk) if (!rst && pw_v && mr_req && mr_ack && !(pw_on && mr_we && (mr_addr == pw_a || pw_b8 && mr_addr[21:5] == pw_a[21:5])))
        $error("nds_fabric: main RAM served another request while a posted word was pending (%m) at %0t", $time);
`endif

    // PWSD: pw_take needs the side path idle, sd_start needs no posted word (and takes no main-RAM unit's clock), so a word is in
    // use from its load to its last read without a load of the other kind
    generate if (PWSD != 0) begin : g_pwsd
        logic [31:0] w_q;
        wire         sd_ld = sd_st == SD_FILL && mr_rvalid && fw[1:0] == sn_addr[3:2];
`ifdef FAB_PWSD_MUT
        always_ff @(posedge clk) if (pw_take || sd_ld) w_q <= sd_ld || !pw_take ? mr_rdata : {wdata[31:1], 1'b0};   // (mutant: a posted word's bit lost)
`else
        always_ff @(posedge clk) if (pw_take || sd_ld) w_q <= pw_take ? wdata : mr_rdata;
`endif
        assign sd_rdata = w_q, pw_d = w_q;
`ifndef ALTERA_RESERVED_QIS
        always_ff @(posedge clk) if (!rst) begin
            if (pw_take && sd_ld) $error("nds_fabric: a posted word and a side-path word in one clock (PWSD)");
            if (pw_v && !pw_g && pw_d !== pw_own) $error("nds_fabric: the posted word is lost (PWSD)");
            if (sd_st == SD_ACK && !sn_we && sd_rdata !== sd_own) $error("nds_fabric: the sound side path's word is lost (PWSD)");
        end
`endif
    end else begin : g_pwsd0
        assign sd_rdata = sd_own, pw_d = pw_own;
    end endgenerate

    // DMA_PACE: the floor between unit starts
    // (eighths of a clk_sys, from R132's DS rows: every 16-bit route 2.07 system cycles a unit -> 33; 32-bit: I/O and
    // the GX port 2.06-2.08 -> 33, OAM 2.08 -> 33, VRAM 3.15 -> 50, palette 3.20 -> 51, main RAM 52 (DMA_PMM floors
    // main->main); the GX FIFO DMA_PACE_GX)
`ifdef FAB_PACE16_MUT
    wire [6:0] pace1 = dm_dst[31:24] == 8'h04 ? (dm_dst[23:6] == 18'h00010 ? 7'(DMA_PACE_GX) : 7'd33)   // (mutant: no 16-bit row)
                    : dm_dst[31:24] == 8'h06 ? 7'd50 : dm_dst[31:24] == 8'h05 ? 7'd51 : dm_dst[31:24] == 8'h07 ? 7'd33 : 7'd52;
`else
    // VRAM -> main RAM, 32-bit: the DS's 4.08 system cycles a unit (R132; the dma_engine bench gave 4.02 under main RAM's
    // destination floor, faster than the DS): 66 eighths (4.125)
`ifdef FAB_VMPACE_MUT
    wire [6:0] pace1 = dm_src[31:24] == 8'h06 && dm_dst[31:24] == 8'h02 && dm_size32 ? 7'd52   // (mutant: main RAM's floor)
`else
    wire [6:0] pace1 = dm_src[31:24] == 8'h06 && dm_dst[31:24] == 8'h02 && dm_size32 ? 7'd66
`endif
                    : dm_dst[31:24] == 8'h04 ? (dm_dst[23:6] == 18'h00010 ? 7'(DMA_PACE_GX) : 7'd33)   // 0x04000400-43F: the GX FIFO
                    : !dm_size32 ? 7'd33
                    : dm_dst[31:24] == 8'h06 ? (dm_src[31:24] == 8'h06 ? 7'd80 : 7'd50)       // VRAM -> VRAM 5.00 (R132)
                    : dm_dst[31:24] == 8'h05 ? 7'd51 : dm_dst[31:24] == 8'h07 ? 7'd33 : 7'd52;
`endif
    // DMA_PAIR: two 16-bit units: twice 33 (2.07 system cycles each), VRAM -> VRAM twice 48 (3.00 each, R132)
`ifdef FAB_PAIR_MUT
    wire [6:0] pace = pace1;                                                       // (mutant: a pair charged as one word)
`else
    // a fill run's writes (sys_dma FILL1: write after write, no unit request) at the DS's 32-bit costs (R132): VRAM 3.00, main RAM
    // 3.07; the 16-bit ones as every route
`ifdef FAB_FLPACE_MUT
    wire dm_fl = 1'b0;                                                             // (mutant: fills without a pace, 1.51 a word)
`else
    wire dm_fl = dm_we && !dm_cpu && dm_src[31:4] == 28'h040000E;
`endif
    wire [6:0] pace = !dm_pair ? (dm_fl && dm_size32 && dm_dst[31:24] == 8'h06 ? 7'd48 : dm_fl && dm_size32 && dm_dst[31:24] == 8'h02 ? 7'd49 : pace1) : dm_src[31:24] == 8'h06 && dm_dst[31:24] == 8'h06 ? 7'd96 : 7'd66;
`endif
    // DMA_PCR: this unit's lateness, up to DMA_PCR; none after a gap (pg at its end: a new run)
    wire [PGW-1:0] pg_late = pg - PGW'(plim);
`ifdef FAB_PCR_MUT
    wire [PGW-1:0] pg_cr = DMA_PCR == 0 ? '0 : PGW'(DMA_PCR);                      // (mutant: credit without lateness)
`else
    wire [PGW-1:0] pg_cr = DMA_PCR == 0 || pg == '1 ? '0 : pg_late > PGW'(DMA_PCR) ? PGW'(DMA_PCR) : pg_late;
`endif
    always_ff @(posedge clk)
        if (rst || DMA_PMM == 0) mg <= 6'd63;     // (DMA_PMM)
        else if (st == S_IDLE && grant[0] && mm_rd) mg <= 6'd1;
        else if (mg != 6'd63) mg <= mg + 6'd1;
    always_ff @(posedge clk)
        if (rst || DMA_PACE == 0) begin pg <= '1; plim <= 4'd0; pfr <= 3'd0; end
        else if (st == S_IDLE && grant[0] && (dm_unit || dm_pair || dm_fl)) begin     // (dm_pair without dm_unit: a fill run's paired write)
            pg <= PGW'(1) + pg_cr;
            pfr  <= pfr + 3'(pace & 7);
            plim <= 4'(pace >> 3) + 4'(({1'b0, pfr} + 4'(pace & 7)) >> 3);
        end else if (pg != '1) pg <= pg + PGW'(1);

    // I/O: one-cycle request on entry to S_WAIT
    // (pocket-now: the second clock of S_GO, so addr, be, wdata -> the I/O registers are 2-clock paths in the SDC;
    // #1322/#1323 addr -> sys_timers, rtc, powcnt1 -0.43 ns; known difference: an I/O access +1 clock)
    assign io_pre   = st == S_GO && tgt == T_IO && !ugw && io_go2;
    // io_tmr: io_pre && the timers' address (nds_sys d_tmr), registered a clock early. io_pre holds from S_GO's second clock
    // until it leaves to S_WAIT (!gx_hold && io_go2); u, ugw and the request don't change in S_GO. The register is here,
    // not in nds_sys, so the fabric's 2-clock request multicycle (build_ds.sh) doesn't cover its one-clock path.
    always_ff @(posedge clk)
        io_tmr <= !rst && st == S_GO && !u_rl && tgt == T_IO && !ugw && !(io_go2 && !gx_hold)
                  && addr[20:12] == 9'd0 && addr[11:4] == 8'h10;
    // synthesis translate_off
    always @(posedge clk)
        if (!rst && io_tmr != (io_pre && addr[20:12] == 9'd0 && addr[11:4] == 8'h10))
            $display("nds_fabric: ERROR: io_tmr %b differs from io_pre and the timer address at %0t", io_tmr, $time);
    // synthesis translate_on
`ifndef SYNTHESIS
    // the SDC's fabric multicycle (scripts/build_ds.sh): an I/O request a clock after addr, be, wdata, we or cpu changed
    logic [31:0] mc_addr, mc_wd;
    logic [3:0]  mc_be;
    logic        mc_we, mc_cpu;
    always_ff @(posedge clk) begin
        mc_addr <= addr; mc_wd <= wdata; mc_be <= be; mc_we <= we; mc_cpu <= cpu;
        if (!rst && io_pre && {mc_addr, mc_wd, mc_be, mc_we, mc_cpu} != {addr, wdata, be, we, cpu})
            $error("nds_fabric: io_pre a clock after its request changed (addr %08x was %08x, wdata %08x was %08x): the 2-clock fabric multicycle",
                   addr, mc_addr, wdata, mc_wd);
    end
`endif
    // Sample the stable request one edge before io_req, including a DMA
    // unit whose source phase replaced addr with its destination.
    wire [21:0] cart_word = addr[23:2];
`ifdef FAB_CART_ALIAS_MUT
    wire cart_data_word = cart_word == 22'h04_0003;
`else
    wire cart_data_word = cart_word == 22'h04_0004;
`endif
    wire cart_low_word = cart_word[21:3] == 19'h0000D && cart_word[2:0] != 3'd7;
    always_ff @(posedge clk) begin
        io_cart_hit <= !rst && (cart_data_word || cart_low_word);
        io_cart_reg <= cart_data_word ? 3'd4 : cart_word[2] ? 3'd5 : {1'b0, cart_word[1:0]};
    end
    logic h_q, g3_q, cr_q;       // IOHQ: gx_hold's and pk_hold's address tests and the region of io_cr, a clock after addr (io_pre is later still: io_go2)
    always_ff @(posedge clk) begin
        h_q  <= !cpu && !addr[12] && (addr[11:10] != 2'd0 || addr[9:5] >= 5'h19);
        g3_q <= !cpu && g3_blk;
`ifdef FAB_IOHQ_MUT
        cr_q <= addr[23:12] == 12'd0 && addr[11:5] == 7'b0011010;                   // (mutant: the ARM7's too)
`else
`ifdef FAB_FQCR_MUT
        cr_q <= !cpu && addr[23:12] == 12'd0 && addr[11:5] == 7'b0011010;                                   // (mutant: any region)
`else
        cr_q <= !cpu && (FQ3 == 0 || tgt == T_IO) && addr[23:12] == 12'd0 && addr[11:5] == 7'b0011010;
`endif
`endif
    end
    assign io_req   = IOHQ != 0 ? io_pre && !(DMA_GX != 0 && !dx_idle && h_q) && !(pk && g3_q) : io_pre && !gx_hold && !pk_hold;
    // (FQ3: tgt is in cr_q, so io_pre's other terms alone)
    assign io_cr    = IOHQ != 0 && cr_q && (FQ3 != 0 ? st == S_GO && !ugw && io_go2 && !(DMA_GX != 0 && !dx_idle && h_q) && !(pk && g3_q) : io_req);
`ifndef ALTERA_RESERVED_QIS
    always_ff @(posedge clk) if (!rst && IOHQ != 0 && (io_req !== (io_pre && !gx_hold && !pk_hold) || io_cr !== (io_req && !cpu && addr[23:5] == 19'h1A)))
        $error("nds_fabric IOHQ: io_req %b, io_cr %b (addr %h, cpu %b)", io_req, io_cr, addr, cpu);
`endif
    assign dx_valid = st == S_GO && ugw && dx_ready;
    assign io_cpu   = cpu;
    assign io_we    = we;
    assign io_be    = be;
    assign io_addr  = addr[23:2];
    assign io_wdata = wdata;

    assign vr_req   = (st == S_WAIT && tgt_q == T_VRAM) || vrp_go || vrr_go;
`ifndef SYNTHESIS
    // synthesis translate_off
    // (an ARM9 read asked for in S_GO is the one S_WAIT goes on asking for, and every ARM9 VRAM read is asked for there)
    logic vrr_ck = 1'b0; logic [31:0] vrr_a;
    always_ff @(posedge clk) begin
        vrr_ck <= !rst && vrr_go; vrr_a <= addr;
        if (!rst && vrr_ck && !(st == S_WAIT && tgt_q == T_VRAM && !we && addr == vrr_a)) $error("nds_fabric VRR: a VRAM read asked for early at %h, then st %0d, target %0d, addr %h", vrr_a, st, tgt_q, addr);
        if (!rst && (DMA_VRP & 4) != 0 && st == S_GO && mst == 2'd1 && !we && tgt == T_VRAM && !vrr_go) $error("nds_fabric VRR: the VRAM read at %h is not asked for early", addr);
    end
    // synthesis translate_on
`endif
`ifdef FAB_VPOST_MUT
    assign vr_wpost = vrp_go && vr_wack && mst == 2'd0;                    // (mutant: no write pulse for the ARM9's: the 2D caches miss it)
`else
    assign vr_wpost = vrp_go && vr_wack;
`endif
    assign gb_req   = GBA_SLOT != 0 && st == S_WAIT && tgt_q == T_GBA;
    assign gb_addr  = addr[25:0];
    assign vr_cpu   = cpu;
    assign vr_dma   = mst == 2'd0;
    assign vr_we    = we;
    assign vr_n8    = bs_vr;
    assign vr_addr  = addr[23:2];
    assign vr_be    = be;
    assign vr_wdata = wdata;

    // (DMA_PW: st never reaches S_MAIN while pw_v, so pw_on has the port to itself)
    wire pw_m = DMA_PW != 0 && pw_on;
`ifdef FAB_W4_HALF_MUT
    wire pw_hb = 1'b0;                                                     // (mutant: the upper half's block written to the lower half)
`else
    wire pw_hb = W4 && pw_hf;
`endif
    assign mr_w4    = W4 && pw_m && pw_b8 && pw_w4;
    assign mr_req   = st == S_MAIN || sd_st == SD_MAIN || ra_st == RA_MAIN || pw_m;
    assign mr_we    = sd_on ? sn_we : pw_m || !ra_on && we;
    assign mr_addr  = sd_on ? sn_addr[21:2] : ra_on ? {B16 ? {raq, 1'b0} : ra_q, 2'b00} : pw_m ? (WGX && pw_b8 ? {pw_a[21:5], pw_hb, 2'd0} : pw_a) : (A9_CWF != 0 && d_line && !we) ? {addr[21:5], 3'd0} : addr[21:2];
    assign mr_be    = sd_on || ra_on ? 4'hF : pw_m ? pw_bm : be;
    assign mr_wdata = sd_on ? sn_wdata : pw_m ? pw_dm : (A9_BW != 0 && blk) ? a9_wdata : wdata;   // (A9_BW 0: blk is a read, mr_wdata unused)
`ifndef SYNTHESIS
    // synthesis translate_off
    always_ff @(posedge clk) if (!rst && A9_BW == 0 && st != S_IDLE && blk && we) $error("nds_fabric: an ARM9 block write with A9_BW 0");
    // synthesis translate_on
`endif
    assign mr_n16   = B16 && !sd_on && ra_on && ran16;
    assign mr_n8    = WGX && pw_m && pw_b8 || !sd_on && !pw_m && (DMA_B8 != 0 && ra_on || !ra_on && (blk || DMA_B8 != 0 && d_line && !we));
    assign a9_wnext = A9_BW != 0 && st == S_MAIN && blk && we && mr_wnext;
    always_ff @(posedge clk) rv9 <= (st == S_FILL && blk && mr_rvalid) || (st == S_WAIT && bs_vr && vr_rv);
    assign a9_rvalid = rv9 || ((ACKQ != 0 ? st == S_DONE : done) && bl_word);

    // answers
    assign done     = st == S_DONE || iof_io || iof_go || (iof_gx && dx_ready);
`ifdef FAB_UALL_ACK_MUT
    assign dm_ack   = done && mst == 2'd0;                                  // (mutant: the unit's read acks too)
`else
    assign dm_ack   = done && mst == 2'd0 && !(DMA_UALL != 0 && u);        // (DMA_UALL: a unit acks with its write)
`endif
    assign dm_rdata = be == 4'hF ? rdata : hw;
`ifdef FAB_WG_PRE_MUT
    wire   wg_pre   = 1'b0;                                                // (mutant: foretold though the read waits for the gathered line)
`else
    wire   wg_pre   = wg_wait;                                             // (the line buffer's 16 bytes can hit in a line whose other half is gathered)
`endif
    // (the state machine's own steps to S_DONE; a parked GX read's answer is not foretold)
    assign a9_pre   = mst == 2'd1 && !we && (st == S_RAM || (st == S_FILL && mr_rvalid && (blk || fw[1:0] == 2'd3))
                   || (st == S_GO && !gx_rel && (tgt == T_NONE || (tgt == T_MAIN && !blk && lb_hit && !(DMA_PW != 0 && pw_v) && !pw_take && !wg_pre)))
                   || (st == S_WAIT && (tgt_q == T_IO ? io_ack && !pk_go : GBA_SLOT != 0 && tgt_q == T_GBA ? gb_ack : vr_ack || (bs_vr && vr_rv)))
                   || (st == S_FR && fr_done && tgt_q != T_IO));
    // ACKQ: timing only, the same answer (docs/results/tsp2-cpu-20261223; #4403: addr -> a9_ack -> arm9_mem's sbr, -1.012 ns, and st).
    // done's other terms are a DMA's alone (mst 0), and a block's address stands still in the clock before S_DONE, so its last-word
    // test comes from a register
    logic bl_l;
    always_ff @(posedge clk) bl_l <= addr[4:2] == 3'd7;
`ifdef FAB_ACKQ_MUT
    wire  a9_ackq = st == S_DONE && mst == 2'd1;                                // (mutant: a block's every word ends it)
`else
    wire  a9_ackq = st == S_DONE && mst == 2'd1 && !(bl_word && (bs_po ? !bs_l : !bl_l));   // (BLK_ST bit 0 moves addr on: its own register)
`endif
    assign a9_ack   = (ACKQ != 0 ? a9_ackq : done && mst == 2'd1 && !bl_more) || (pk && gxp_done);
`ifndef SYNTHESIS
    // synthesis translate_off
    always_ff @(posedge clk) if (!rst && ACKQ != 0 && (a9_ackq !== (done && mst == 2'd1 && !bl_more) || ((st == S_DONE) !== done && bl_word)))
        $error("nds_fabric ACKQ: answer %b, not %b (st %0d, addr %h)", a9_ackq, done && mst == 2'd1 && !bl_more, st, addr);
    // synthesis translate_on
`endif
`ifndef ALTERA_RESERVED_QIS
    logic  pre_q;
    always_ff @(posedge clk) begin
        pre_q <= !rst && a9_pre;
        if (!rst && pre_q && !a9_ack && !a9_rvalid) $error("nds_fabric: a9_pre without an answer the clock after");
        if (!rst && WGX && DMA_PW == 0) $error("nds_fabric: DMA_WG / A9_WG without DMA_PW");
    end
`endif
    assign a9_rdata = pk && gxp_done ? gxp_rdata : rdata;
    assign a7_ack   = done && mst == 2'd2;
    assign a7_rdata = rdata;
    assign sn_ack   = (done && mst == 2'd3) || sd_st == SD_ACK;
    assign sn_rdata = sd_st == SD_ACK ? sd_rdata : rdata;

    wire   sd_mon     = sd_st == SD_ACK && sn_we;
    wire   bk_mon     = a9_wnext;                 // a block write's words, one by one
    assign mon_we     = (done && we && (A9_BW == 0 || !blk)) || sd_mon || bk_mon;
    assign mon_master = sd_mon ? 2'd3 : mst;
    assign mon_cpu    = sd_mon ? 1'b1 : cpu;
    assign mon_addr   = sd_mon ? {sn_addr[31:2], 2'b00} : bk_mon ? {addr[31:5], bk, 2'b00} : addr;
    assign mon_be     = sd_mon ? 4'hF : bk_mon ? 4'hF : be;
    assign mon_wdata  = sd_mon ? sn_wdata : bk_mon ? a9_wdata : wdata;
endmodule
