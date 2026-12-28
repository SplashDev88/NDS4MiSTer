// The save states' packer: LZ4's token format on independent 16 KiB blocks, small enough to run from the ITCM.
// lz_pack: packed bytes, or 0 when it does not get under `max`. ht: 4096 entries, cleared here.
#define BLK 16384
#define HB 12

static u8* put_len(u8* o, u32 n)
{
    while (n >= 255) { *o++ = 255; n -= 255; }
    *o++ = (u8)n;
    return o;
}

LZFN u32 lz_pack(const u8* in, u8* out, u32 max, u16* ht)
{
    u32* hw = (u32*)ht;
    for (u32 i = 0; i < (1u << HB) / 2; i++) hw[i] = 0;
    // (word steps: a match starts on a word, 4 bytes or more, and grows both ways from there)
    const u8 *p = in, *lit = in, *end = in + BLK;
    u8 *o = out, *olim = out + max - 8;
    u32 miss = 0;
    while (p < end - 8)
    {
        u32 v = *(const u32*)p, h = (v * 2654435761u) >> (32 - HB);
        const u8* m = in + ht[h];
        ht[h] = (u16)(p - in);
        if (*(const u32*)m != v || m >= p) { p += 4 + ((miss++ >> 5) << 2); continue; }
        miss = 0;
        const u32 *a = (const u32*)p + 1, *b = (const u32*)m + 1, *we = (const u32*)end;
        while (a < we && *a == *b) { a++; b++; }
        const u8 *e = (const u8*)a, *f = (const u8*)b;
        while (e < end && *e == *f) { e++; f++; }
        while (p > lit && m > in && p[-1] == m[-1]) { p--; m--; }
        u32 nl = (u32)(p - lit), ml = (u32)(e - p) - 4, off = (u32)(p - m);
        if (o + nl + nl / 255 + ml / 255 + 8 > olim) return 0;
        u8* t = o++;
        *t = (u8)((nl < 15 ? nl : 15) << 4 | (ml < 15 ? ml : 15));
        if (nl >= 15) o = put_len(o, nl - 15);
        while (nl--) *o++ = *lit++;
        *o++ = (u8)off; *o++ = (u8)(off >> 8);
        if (ml >= 15) o = put_len(o, ml - 15);
        lit = e;
        p = (const u8*)(((uptr)e + 3) & ~(uptr)3);
    }
    u32 nl = (u32)(end - lit);
    if (o + nl + nl / 255 + 4 > olim) return 0;
    *o++ = (u8)((nl < 15 ? nl : 15) << 4);
    if (nl >= 15) o = put_len(o, nl - 15);
    while (nl--) *o++ = *lit++;
    return (u32)(o - out);
}

// 0: the block came out whole; else damaged input (nothing outside out[0..BLK) is written)
LZFN u32 lz_unpack(const u8* in, u32 n, u8* out)
{
    const u8* e = in + n;
    u8 *o = out, *oe = out + BLK;
    while (in < e)
    {
        u32 t = *in++, l = t >> 4, b;
        if (l == 15) do { if (in >= e) return 1; l += b = *in++; } while (b == 255);
        if (l > (u32)(oe - o) || l > (u32)(e - in)) return 2;
        while (l--) *o++ = *in++;
        if (in >= e) break;
        if (e - in < 2) return 3;
        u32 off = in[0] | (u32)in[1] << 8; in += 2;
        l = t & 15;
        if (l == 15) do { if (in >= e) return 1; l += b = *in++; } while (b == 255);
        l += 4;
        if (!off || off > (u32)(o - out) || l > (u32)(oe - o)) return 4;
        const u8* m = o - off;
        while (l--) *o++ = *m++;
    }
    return o != oe;
}
