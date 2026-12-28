// The ARM9's half of the save states' program: it decides when, packs the memories and puts everything back.
#include "ss.h"
#define LZFN static __attribute__((noinline))
#include "lz.h"
#include "gxwords.h"
#define S ((struct ss*)0xFFFF6E00)
#define SRAM 0x03800000u                // (C_MODE) the external SRAM: ARM7 WRAM, shared WRAM at 0x10000, the registers kept at 0x20000
#define K9 (SRAM + 0x20000)
#define K7 (SRAM + 0x22000)
#define LCDC 0x06800000u
#define DTCM 0x0B000000u                // where the program puts the DTCM: the packed block
#define HASH ((u16*)0x2000)             // in the ITCM, with the block at 0x4000 (the code runs from the window, through the instruction cache)
#define BLOCK ((u8*)0x4000)
enum { OFF_ITCM = 0x800, OFF_DTCM = 0x8800, OFF_STREAM = 0xC800, BUF = 0x400000 };
#ifndef SS_LROM_MUT
enum { LOAD_ROM = 0 };                  // a load does not look at the card's ROM transfer
#else
enum { LOAD_ROM = 1 };                  // (mutant, as before 2026-12-24)
#endif
#ifndef FRAMES_MAX
#define FRAMES_MAX 300
#endif
enum { GIVE_UP = FRAMES_MAX };                 // frames: no save at all. After cfg[2] frames awake: the first frame with nothing under way
#define MAGIC 0x5353444Eu               // "NDSS"
#define VERSION 3u                      // 2: IF in struct ss (a state of version 1 loads with none pending). 3: DISP_1DOT_DEPTH among the
                                        // registers kept (before: its reset value)
_Static_assert(__builtin_offsetof(struct ss, step) == 0x258 && sizeof(struct ss) <= 0x400, "tools/ds/ss_why.py REC; the window's next part");
struct head { u32 magic, version, bytes, sum, game, main_bytes; };

// (the test bench's patch: a shorter main RAM, a shorter wait for the sleep, and for the ARM9 behind a wait for interrupt)
__attribute__((section(".rodata.cfg"))) const volatile u32 cfg[4] = { 0x47464353, 0x400000, 150, 30 };

static void cpw(const u32* s, u32* d, u32 n) { while (n--) *d++ = *s++; }
static u32 k16(u32 a) { return *(vu16*)(K9 + a); }
static u32 k32(u32 a) { return *(vu32*)(K9 + a); }
static void i16(u32 a) { R16(IO + a) = k16(a); }
static void i32(u32 a) { R32(IO + a) = k32(a); }

// ---- the state's buffer: SDRAM through the VRAM port, 512 KiB a page
__attribute__((section(".data"))) static u32 pos = 1, sum = 1, room = 1;
static u32* itcm(void) { u32* p; __asm__("mov %0, #0" : "=r"(p)); return p; }        // (address 0, hidden from the compiler)
static inline __attribute__((always_inline)) void page(u32 p)
{
    // The port holds one or two read lines, and they do not know the page. Two reads from two lines next to each other replace both,
    // whether the lines are taken by turns or by address bit 5 (nds_vram VR_PFS), and the two rounds read other lines, so that every
    // read goes to the SDRAM: first the writes drained, then no line of the old page kept, in either direction (flush_test.sh)
    for (u32 k = 0; k < 2; k++)
    {
        (void)R32(LCDC + 0xA3F00 + 0xC0 * k); (void)R32(LCDC + 0xA3F20 + 0xC0 * k);
        if (!k) R8(CTL) = C_RUN | C_MODE | p << 4;
    }
}
static __attribute__((noinline)) void put(const u32* s, u32 words)
{
    u32 p = pos, x = sum;
    if (p + 4 * words > BUF) { room = 0; return; }
    while (words)
    {
        u32 n = (0x80000 - (p & 0x7FFFF)) / 4;
        if (n > words) n = words;
        words -= n;
        page(8 + (p >> 19));
        vu32* d = (vu32*)(LCDC + (p & 0x7FFFF));
        p += 4 * n;
        do { u32 w = *s++; *d++ = w; x = (x << 1 | x >> 31) ^ w; } while (--n);
    }
    pos = p; sum = x;
    page(0);
}
static __attribute__((noinline)) void get(u32* d, u32 words)
{
    u32 p = pos;
    while (words)
    {
        u32 n = (0x80000 - (p & 0x7FFFF)) / 4;
        if (n > words) n = words;
        words -= n;
        page(8 + (p >> 19));
        const vu32* s = (const vu32*)(LCDC + (p & 0x7FFFF));
        p += 4 * n;
        do *d++ = *s++; while (--n);
    }
    pos = p;
    page(0);
}
// the buffer's checksum over [OFF_ITCM, end); each 512 KiB's end is kept (struct ss)
static u32 check(u32 end)
{
    u32 p = OFF_ITCM, x = 0;
    while (p < end)
    {
        u32 e = (p | 0x7FFFF) + 1;
        if (e > end) e = end;
        page(8 + (p >> 19));
        const u32 *s = (const u32*)(LCDC + (p & 0x7FFFF)), *l = s + (e - p) / 4;
        vu32* r = &S->x[p >> 19];
        p = e;
#define W1 x = (x << 1 | x >> 31) ^ *s++;
        while (s < l) { W1 W1 }
        *r = x;
    }
    page(0);
    return x;
}

static u32 pack(u32 a, u32 bytes)
{
    for (; bytes; bytes -= BLK, a += BLK)
    {
        u32 any = 0, *d = (u32*)BLOCK;
        const vu32* s = (const vu32*)a;
        for (u32 i = 0; i < BLK / 4; i++) any |= d[i] = s[i];
        u32 n = any ? lz_pack(BLOCK, (u8*)DTCM, BLK, HASH) : 0, h = !any ? 0 : n ? n : BLK;
        put(&h, 1);
        if (h) put(n ? (u32*)DTCM : d, (h + 3) / 4);
    }
    return 0;
}
static u32 unpack(u32 a, u32 bytes)
{
    for (; bytes; bytes -= BLK, a += BLK)
    {
        u32 h, *s = (u32*)BLOCK;
        vu32* d = (vu32*)a;
        get(&h, 1);
        if (h > BLK) return 1;
        if (h == BLK) get(s, BLK / 4);
        else if (h) { get((u32*)DTCM, (h + 3) / 4); if (lz_unpack((u8*)DTCM, h, BLOCK)) return 1; }
        else for (u32 i = 0; i < BLK / 4; i++) s[i] = 0;
        for (u32 i = 0; i < BLK / 4; i++) d[i] = s[i];
    }
    return 0;
}

// the same with the stack in the ITCM's free 8 KiB: the window's is the slow external SRAM
static u32 fast(u32 (*f)(u32, u32), u32 a, u32 b)
{
    register u32 r0 __asm__("r0") = a, r1 __asm__("r1") = b, r2 __asm__("r2") = (u32)f;
    __asm__ volatile("mov r4, sp\n mov sp, #0x2000\n blx r2\n mov sp, r4" : "+r"(r0), "+r"(r1), "+r"(r2) :: "r3", "r4", "r12", "lr", "memory", "cc");
    return r0;
}

// the four memories of a state: main RAM, the SRAM's WRAM and kept registers, VRAM. Not 0: a damaged block
static __attribute__((noinline, minsize)) u32 all(u32 (*f)(u32, u32))
{
    static const u32 t[8] = { 0x02000000, 0, SRAM, 0x18000, K9, 0x4000, LCDC, 0xA4000 };
    for (u32 i = 0; i < 8; i += 2) if (fast(f, t[i], i ? t[i + 1] : cfg[1])) return 1;
    return 0;
}

// ---- CP15 (the order of struct ss's list)
#define CP(f) f(0, c2, c0, 0) f(1, c2, c0, 1) f(2, c3, c0, 0) f(3, c5, c0, 2) f(4, c5, c0, 3) f(5, c6, c0, 0) f(6, c6, c1, 0) \
    f(7, c6, c2, 0) f(8, c6, c3, 0) f(9, c6, c4, 0) f(10, c6, c5, 0) f(11, c6, c6, 0) f(12, c6, c7, 0) f(13, c9, c1, 0) f(14, c9, c1, 1)
#define CPR(i, n, m, o) __asm__ volatile("mrc p15, 0, %0, " #n ", " #m ", " #o : "=r"(v)); S->cp15[i] = v;
#define CPW(i, n, m, o) v = S->cp15[i]; __asm__ volatile("mcr p15, 0, %0, " #n ", " #m ", " #o :: "r"(v));
static void tcm(u32 d, u32 i, u32 ctl)
{
    __asm__ volatile("mcr p15, 0, %0, c9, c1, 0\n mcr p15, 0, %1, c9, c1, 1\n mcr p15, 0, %2, c1, c0, 0" :: "r"(d), "r"(i), "r"(ctl));
}

// the program's own map: everything allowed, code cached, data not
static void mpu_on(void)
{
    __asm__ volatile(
        "mcr p15, 0, %0, c6, c1, 0\n mcr p15, 0, %0, c6, c2, 0\n mcr p15, 0, %0, c6, c3, 0\n mcr p15, 0, %0, c6, c4, 0\n"
        "mcr p15, 0, %0, c6, c5, 0\n mcr p15, 0, %0, c6, c6, 0\n mcr p15, 0, %0, c6, c7, 0\n mcr p15, 0, %1, c6, c0, 0\n"
        "mcr p15, 0, %0, c2, c0, 0\n mcr p15, 0, %2, c2, c0, 1\n mcr p15, 0, %0, c3, c0, 0\n"
        "mcr p15, 0, %3, c5, c0, 2\n mcr p15, 0, %3, c5, c0, 3" :: "r"(0), "r"(0x3F), "r"(1), "r"(3));
}

// ---- the geometry engine
static u32 gx(u32 a)                    // a word of its register file
{
    u32 s = (a - 0x278 + 25) & 0x7FF;
    R8(CTL + 1) = 0x80 | s >> 4;
    return R32(IO + 0x640 + 4 * (s & 15));
}
static u32 gx_idle(void) { return !(R32(IO + 0x600) & 0x09FF0000); }
static void gx_wait(void) { for (u32 i = 0; i < 2000000 && !gx_idle(); i++) ; }
static void g(u32 a, u32 v)
{
    while (R32(IO + 0x600) & 0x01FF0000)
        ;
    R32(IO + a) = v;
}
static void mtx(const u32* m) { for (u32 i = 0; i < 16; i++) g(0x458, m[i]); }
static void mode(u32 m) { g(0x440, m); }
static u32 c5(const u32* p, u32 sh) { return (p[0] >> sh & 31) | (p[1] >> sh & 31) << 5 | (p[2] >> sh & 31) << 10; }

// a colour: its command's parameter, bit 31 set (an engine that takes the materials and lights in hardware), or three words
static u32 raw5(const u32* w, u32 m, u32 v) { return w[0] >> 31 ? w[0] & m : v; }
static void frame_end(void);
__attribute__((noinline, minsize)) static void gx_replay(const u32* rf, u32 gxstat)     // (once a load: small, not fast)
{
    mode(2);
    for (u32 l = 0; l < 4; l++)
    {
        const u32* w = rf + 0x100 + 16 * l;     // direction (negated, already transformed: 11 bits), reciprocal, colour
        // the parameter has 10 bits, so the direction goes into the vector matrix: (-512, 0, 0) times 8 w gives -w exactly
        g(0x454, 0);                            // (0x468 multiplies: there is no 3x3 load)
        for (u32 i = 0; i < 9; i++) g(0x468, i < 3 ? w[i] * 8 : 0);
        g(0x4C8, 0x200 | l << 30);
        g(0x4CC, raw5(w + 4, 0x7FFF, c5(w + 4, 0)) | l << 30);
    }
    g(0x4C0, raw5(rf + 0x158, 0x7FFF7FFF, c5(rf + 0x158, 0) | c5(rf + 0x15B, 9) << 16));
    g(0x4C4, raw5(rf + 0x15E, 0x7FFFFFFF, c5(rf + 0x15E, 0) | (rf[0x0E1] & 1) << 15 | c5(rf + 0x161, 0) << 16));
    for (u32 i = 0; i < 128; i += 4) g(0x4D0, rf[0x180 + i] | rf[0x181 + i] << 8 | rf[0x182 + i] << 16 | rf[0x183 + i] << 24);
    for (u32 i = 0; i < 31; i++)
    {
        mode(2); mtx(rf + 0x600 + 16 * i);      // (sets both)
        mode(1); mtx(rf + 0x400 + 16 * i);
        g(0x44C, i);
    }
    gx_wait();
    for (u32 i = R32(IO + 0x600) >> 8 & 31; i != (rf[0x0D7] & 31); i = (i + 1) & 31) g(0x444, 0);
    // (a push stores: the entries it went over again)
    for (u32 i = 0; i < (rf[0x0D7] & 31); i++) { mode(2); mtx(rf + 0x600 + 16 * i); mode(1); mtx(rf + 0x400 + 16 * i); g(0x44C, i); }
    mode(0); gx_wait();
    if ((gxstat >> 13 & 1) != (R32(IO + 0x600) >> 13 & 1)) { if (gxstat >> 13 & 1) g(0x444, 0); else g(0x448, 1); }
    mtx(rf + 0x0B0); g(0x44C, 0);
    mode(3); mtx(rf + 0x0C0); g(0x44C, 0);
    mode(0); mtx(rf + 0x000);
    mode(2); mtx(rf + 0x020);
    mode(1); mtx(rf + 0x010);
    mode(3); mtx(rf + 0x030);
    mode(rf[0x0D0] & 3);
    g(0x580, gxw_viewport(rf + 0x167));
    g(0x4A4, rf[0x0D2]); g(0x4A8, rf[0x0D4]); g(0x4AC, rf[0x0D6]);
    g(0x540, rf[0x0DD]); frame_end();       // the last swap's parameter: the list the game sends now is drawn by it
    gx_wait();
}

static void frame_end(void)             // the next VBlank's start
{
    while (R16(IO + 6) >= 192) ;
    while (R16(IO + 6) < 192) ;
}

// whatever the DS was drawing is dropped (a load)
__attribute__((noinline, minsize)) static void gx_clear(void)     // (once a load: small, not fast)
{
    R32(IO + 0x600) = 0x8000;
    for (u32 i = 0; i < 128; i++) R32(IO + 0x400) = 0;      // the parameters a packed word still waits for (4 x 32), then nothing
    gx_wait();
#ifndef SS_SYNC_MUT                     // (mutant: the count stays)
    // a command begun through its own port keeps its count of parameters, which only a command of more than one ends:
    // VTX_16 (2), MTX_SCALE (3), VTX_16 end any (docs/results/geo-fast-20261223/save-state-inside-a-command.md)
    g(0x48C, 0); g(0x46C, 0x1000); g(0x48C, 0);
#endif
    g(0x504, 0);
    // three swaps: what these words drew must not stay. A box or position test begun so stays counted (one a word; its end takes
    // 3 or 2 off) and GXSTAT bit 0 busy for good: a POS_TEST (2) that ends another command's two words takes one off.
    // Read a frame later: the engine holds the bit too until a test's result is there
    for (u32 i = 0; i < 3; i++)
    {
        g(0x540, 0); frame_end(); gx_wait();
#ifndef SS_TEST_MUT                     // (mutant: the test stays busy)
        if (i < 2 && (R32(IO + 0x600) & 1)) { g(0x48C, 0); g(0x5C4, 0); }
#endif
    }
}

// the last step. The state's DMAs and, in a load, its card; a card's block of the game that was thrown away is read to its end
// first. It may need the Pocket, which may serve none before it has the load's answer: so the answer comes before. From then on the window takes
// no write (nds_fabric bt_w), from either CPU: the ARM7 has made its last, and the stack is the window's in the SRAM's other view
__attribute__((noinline, minsize, used)) u32 last9(u32 ok)
{
    u32 c, a;
#ifdef SS_ANS_MUT                       // (mutant: the block first, then the answer)
    if (ok == C_DONE) for (; (c = R32(IO + 0x1A4)) >> 31;) if (c >> 23 & 1) (void)R32(0x04100010);
#endif
    if (R32(CTL) & S_LOAD && ok & C_DONE)
    {
        R8(CTL) = C_RUN | C_DONE | C_MODE;
        while (R32(CTL) & S_LOAD) ;
        ok = 1 << 16;                   // (DONE would answer a request that came since)
        while ((c = R32(IO + 0x1A4)) >> 31)
        {
            if (c >> 23 & 1) (void)R32(0x04100010);
            if (R32(CTL) & (S_SAVE | S_LOAD)) R8(CTL) = C_MODE;         // the next request already: RUN would hold the reads (nds_fetch_hold)
        }
        c = k16(0x204); a = c & 0x800 ? K7 : K9;                        // (its owner's; ROMCTRL holds nothing but the transfer)
        R16(IO + 0x1A0) = R16(a + 0x1A0); R32(IO + 0x1A8) = R32(a + 0x1A8); R32(IO + 0x1AC) = R32(a + 0x1AC);
        R16(IO + 0x204) = c;
    }
    for (u32 i = 0; i < 4; i++)
    {
        a = 0xB0 + 12 * i; c = S->c9.dma[i];
        if (!((c >> 27) & 7)) c &= 0x7FFFFFFF;
        if (R32(IO + a + 8) >> 31) continue;                            // (a refused load: the card's DMA never stopped)
        i32(a); i32(a + 4); R32(IO + a + 8) = c;
    }
    return ok;
}

// the card, if the ARM9's: no save command under way (busy, or the chip held selected) and, for a save, no ROM transfer
static u32 card9(u32 rom)
{
    u32 a = R16(IO + 0x1A0);
    return (R16(IO + 0x204) & 0x800) || !((rom && R32(IO + 0x1A4) >> 31) || (a & 0x80) || (a & 0x2040) == 0x2040);
}

// (a load) the save chip's write enable on: a state saved between a write enable and its write goes on, in a chip made new by
// a wake as well (this chip keeps the bit from the game's first write on, as melonDS's)
static void spi_b(u32 cnt, u32 v) { R16(IO + 0x1A0) = cnt; R16(IO + 0x1A2) = v; while (R16(IO + 0x1A0) & 0x80) ; }
static void save_wren(void)
{
    if (k32(0xF00) & 2) spi_b(0xA040, 0);       // (an infrared cart, BOOTCTL bit 1: the chip behind a pass-through byte)
    spi_b(0xA000, 6);
    R16(IO + 0x1A0) = 0;
}

static u32 quiet(u32 slept, u32 n)
{
    if (S->quiet7 != 3 || !card9(1)) return 0;
#ifndef SS_WFI_MUT                      // (mutant: any frame)
    // GXSTAT is idle too while the engine holds a part of a command, which a state cannot keep. An ARM9 stopped just behind a wait
    // for interrupt (MCR p15, 0, Rd, c7, c0, 4) has nothing half sent, nor has a list DMA (start mode 7) that is not on.
    // For cfg[3] frames only that; then any frame, for a game that never waits so
    if (!slept && n <= cfg[2] + cfg[3])
    {
        if ((R32(S->r9.pc - 4) & 0xFFFF0FFF) != 0xEE070F90) return 0;
        for (u32 a = IO + 0xB8; a < IO + 0xE8; a += 12) if ((R32(a) & 0xB8000000) == 0xB8000000) return 0;
    }
#endif
    // (the 3D engine ends what the game has sent, the CPUs held here: with GX_BSYE it is busy for some 0.1 ms after a VBlank that takes a swap)
    for (u32 i = 0; !gx_idle(); i++) if (i == 1000) return 0;
    if (slept) return 1;
    return !(R16(IO + 0x1A0) & 0x40) && !(R32(IO + 0x604) & 0xFFF) && !(R32(IO + 0x64) >> 31);
}

static u32 again(void) { R8(CTL) = C_RUN; R8(CTL) = 0; return 0; }          // the trap falls; the next VBlank raises it

__attribute__((minsize)) u32 main9(void)     // (once a state: small, not fast)
{
    u32 st = R32(CTL), load = st & S_LOAD, slept = st & S_SLEEP, ok = 1, work = 0, v = 0, ver = VERSION;
    R8(CTL + 1) = 0x80;                 // the lid closed: the game puts the DS to sleep
    u32 n = S->count + 1;
    S->count = n;
    if (load) { S->step = 1; S->frames = n; }
    for (u32 i = 0; i < 20000 && !S->in7; i++) ;
    // (a film reads the card without a gap. A save waits here for the block under way, which the card's DMA ends while the game stands
    // still. A load does not wait: the block may need the Pocket, which may serve none before the answer: last9)
#ifndef SS_FILM_MUT                     // (mutant: a save looks once a frame)
    if (!load && n > cfg[2]) for (u32 i = 0; i < 5000 && R32(IO + 0x1A4) >> 31; i++) ;
#endif
    if (!S->in7 || (load ? !(S->quiet7 & 2) || !card9(LOAD_ROM) : !(slept || n > cfg[2]) || !quiet(slept, n)))
    {
        if (n < GIVE_UP) return again();
        S->count = 0; R8(CTL) = C_RUN;
        return C_ERR;
    }
    R8(CTL) = C_RUN | C_MODE;
    S->go = load ? GO_LOAD : GO_SAVE;

    // ---- what the DS has in registers, then the machine held still
    for (u32 i = 0; i < 4; i++)
    {
        S->c9.tmr[i] = R16(IO + 0x100 + 4 * i); S->c9.dma[i] = R32(IO + 0xB8 + 12 * i);
        R16(IO + 0x102 + 4 * i) = 0;
        // (a load leaves a card's DMA on until the state is known to be good: refused, the game's block goes on)
        if (!load || (S->c9.dma[i] >> 27 & 7) != 5) R32(IO + 0xB8 + 12 * i) = 0;
    }
    S->if9 = R32(IO + 0x214);
    S->capcnt = R32(IO + 0x64); S->gxstat = R32(IO + 0x600);
    R32(IO + 0x64) = 0; R32(IO) = 0; R32(IO + 0x1000) = 0;
    R16(IO + 0x304) = 0x820F;           // everything on: a unit that is off gives and takes nothing
    n = 0;
    if (R16(IO + 0x184) & 0x8000) while (!(R16(IO + 0x184) & 0x100) && n < 16) S->c9.rx[n++] = R32(0x04100000);
    S->c9.rxn = n;
    CP(CPR)
    mpu_on();
    v = (S->r9.ctl | 0x1001) & ~4u;
    __asm__ volatile("mcr p15, 0, %0, c1, c0, 0" :: "r"(v));
    v = 0;
    while (!S->at7) ;
    for (u32 i = 0; i < 9; i++) if (i != 7) R8(IO + 0x240 + i) = 0x80;      // every VRAM bank to the ARM9
    R8(IO + 0x249) = 0x80;

    // ---- the TCMs: kept as they are first, then the program's own work space
    if (load)
    {
        struct head* h = (struct head*)S->h;
        S->step = 2;
        pos = 0; get(S->h, sizeof *h / 4);
        ver = h->version; S->game = R32(0x023FFE0C);
        if (h->magic != MAGIC || ver - 1 > VERSION - 1 || h->bytes <= OFF_STREAM || h->bytes > BUF || (h->bytes & 31) ||
            h->main_bytes != cfg[1] || h->game != S->game ||                            // another game's state: refused
            check(h->bytes) != h->sum) { ok = 0; load = 0; S->go = GO_SAVE; goto back; }     // the DS goes on as it was, as after a save
        S->step = 3;
    }
    tcm(DTCM | 0x0A, 0x0C, (S->r9.ctl | 0x51001) & ~0xA0004u);
    if (!load)
    {
        pos = OFF_ITCM; sum = 0; room = 1;
        put(itcm(), 0x2000);
        put((u32*)DTCM, 0x1000);
    }
    work = 1;
    if (load)
    {
        // a DMA cut off between two pieces of a 3D list keeps its count (sys_dma inprog) for the channel's next one: run out
        // here, a word of the fill registers onto itself
        for (u32 a = IO + 0xB0; a < IO + 0xE0; a += 12)
        {
            R32(a + 8) = 0; R32(a) = R32(a + 4) = IO + 0xE0; R32(a + 8) = 0x85400001;
            while (R32(a + 8) >> 31) ;
        }
        R16(IO + 0x204) = R16(IO + 0x204) & ~0x800;                     // the card to the ARM9 (its block: last9)
        save_wren(); gx_clear(); }

    // ---- the last block: palette, OAM, this program's record, the geometry engine's register file
    u32* m = (u32*)BLOCK;
    if (!load)
    {
        pos = OFF_STREAM;
        all(pack);
        for (u32 i = 0; i < 0x200; i++) { m[i] = R32(0x05000000 + 4 * i); m[0x200 + i] = R32(0x07000000 + 4 * i); }
        cpw((u32*)S, m + 0x400, 0x200);
        for (u32 i = 0; i < 0x800; i++) m[0x600 + i] = i >= 0x260 && i < 0x278 ? 0 : gx(i);
        for (u32 i = 0xE00; i < 0x1000; i++) m[i] = 0;
        u32 h = BLK;
        put(&h, 1); put(m, BLK / 4);
        ok = room;
        for (h = 0; pos & 31;) put(&h, 1);
        struct head hd = { MAGIC, VERSION, pos, sum, R32(0x023FFE0C), cfg[1] };
        v = pos;
        if (ok) { pos = 0; put((u32*)&hd, sizeof hd / 4); }
        v = (v + 2047) >> 11;
    }
    else
    {
        pos = OFF_STREAM; v = 0;
        ok = !all(unpack); S->step = 5 - ok;
        u32 h;
        get(&h, 1); get(m, BLK / 4);
        for (u32 i = 0; i < 0x200; i++) { R32(0x05000000 + 4 * i) = m[i]; R32(0x07000000 + 4 * i) = m[0x200 + i]; }
        cpw(m + 0x400, (u32*)S, __builtin_offsetof(struct ss, state_end) / 4);
        if (ver < 2) S->if9 = S->if7 = 0;
        if (ver < 3) R32(K9 + 0x610) = 0x7FFF;
        // (a FIFO with words in it is not empty: a send FIFO IRQ pending with them came from this program's own reading at
        // the save, and rises by itself when the game has read them)
        if (S->c7.rxn) S->if9 &= ~0x20000;
        if (S->c9.rxn) S->if7 &= ~0x20000;
        // BOOTCTL: the cart's kind and save chip. Never bit 8 (KEY1): a load is taken only once the card is in its data mode, and
        // after a start with Skip Firmware On the bit would put it back before that; nor bit 0 (raw reads: the boot program's)
        R32(IO + 0xF00) = k32(0xF00) & ~0x101u;
        gx_replay(m + 0x600, S->gxstat);
        R32(SRAM + 0x28808) = cheats_from(R32(0x023FF880), R32(0x023FF884));        // the cheats' list (sw/cheats/cheat.h started)
    }
back:
    for (u32 i = 0; i < 0x520; i += 4) R32(0xFFFF6800 + i) = R32(K7 + i);   // the ARM7's registers, where it can see them

    // ---- the registers back (the order of census's io9.txt), POWCNT1 last
    R8(CTL + 1) = 0x80;
    R16(IO + 0x204) = load ? k16(0x204) & ~0x800 : k16(0x204);              // (last9)
    R8(IO + 0x247) = *(vu8*)(K9 + 0x247);
    S->at9 = 2;
    for (u32 i = 0; i < 10; i++) if (i != 7) R8(IO + 0x240 + i) = *(vu8*)(K9 + 0x240 + i);
    for (u32 e = 0; e < 0x2000; e += 0x1000)
    {
        for (u32 a = 8; a < 0x56; a += 2) if (a != 0x4E) i16(e + a);
        i16(e + 0x6C);
        i32(e);
    }
    i16(0x60);
    for (u32 a = 0x330; a < 0x3C0; a += 4) if (a < 0x344 || a >= 0x350) i32(a);
    R32(IO + 0x64) = S->capcnt;
    R32(IO + 0x600) = S->gxstat & 0xC0000000;
    i16(0x610);
    for (u32 a = 0xE0; a < 0xF0; a += 4) i32(a);
    i16(0x280); for (u32 a = 0x290; a < 0x2A0; a += 4) i32(a);
    i16(0x2B0); i32(0x2B8); i32(0x2BC);
    R8(IO + 0x300) = *(vu8*)(K9 + 0x300);
    R16(IO + 0x180) = k16(0x180) & 0x4F00;
    R16(IO + 0x184) = (k16(0x184) & 0x8404) | 8;
    R16(IO + 4) = k16(4) & 0xFFB8;
    i16(0x132);
    n = 0;
    if (load) n = if_back(S->if9);
    // the timers last (they run on from here). A timer whose flag is still to raise overflows once more first
    for (u32 i = 0; i < 4; i++, n >>= 1)
    {
        u32 a = 0x100 + 4 * i;
        if (n & 1) RAISE(IO + a);
        R16(IO + a) = S->c9.tmr[i]; i16(a + 2); i16(a);
    }
    while (S->at7 < 2) ;
    S->at9 = 3;
    for (u32 i = 0; i < S->c7.rxn; i++) R32(IO + 0x188) = S->c7.rx[i];
    i32(0x210); i32(0x208);
    i16(0x304);

    // ---- the TCMs' own words and places (VRAM's port is the buffer's once more, its banks are the game's: the ARM7's copy of
    // the page does not matter, it is in the window)
    for (u32 i = 0; i < 4; i++) R8(IO + 0x240 + i) = 0x80;
    while (S->at7 < 3) ;
    if (work)
    {
        pos = OFF_ITCM;
        get(itcm(), 0x2000);
        get((u32*)DTCM, 0x1000);
    }
    for (u32 i = 0; i < 4; i++) R8(IO + 0x240 + i) = *(vu8*)(K9 + 0x240 + i);
    v <<= 16;
    ok = v | (ok ? C_DONE : C_ERR);
    tcm(0, 0, S->r9.ctl & ~0x51005u);   // (the game's map allows no data here: off until the last instruction)
    CP(CPW)
    S->go = 0; S->count = 0; S->at7 = 0; S->at9 = 0;
    R8(CTL) = C_RUN | C_MODE;
    // (last9 with the stack at the window's other address, 0x03824000 for 0xFFFF4000: the same words, so below main9's own frame, not at its top)
    register u32 r0 __asm__("r0") = ok, r1 __asm__("r1") = 0x03824000u - 0xFFFF4000u;
    __asm__ volatile("mov r4, sp\n add sp, sp, r1\n bl last9\n mov sp, r4" : "+r"(r0), "+r"(r1) :: "r2", "r3", "r4", "r12", "lr", "memory", "cc");
    return r0;
}
