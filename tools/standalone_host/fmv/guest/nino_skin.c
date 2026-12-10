// SPDX-License-Identifier: GPL-3.0-or-later
// Mirror the position and direction matrices used by Ni no Kuni's skinning
// routine. All FIFO writes still reach the DS. A cache miss uses both SDK reads.
typedef unsigned U;
typedef int S;
typedef struct {
    S p[12], v[9];
} Pair;

static Pair current, stack[32];
static U slots, live, armed, hit;
static const S *factor;
static const S identity[12] = {4096,0,0, 0,4096,0, 0,0,4096, 0,0,0};

// The geometry engine shifts the signed 64-bit sum once, after all products.
static inline S dot(const S *a, const S *b)
{
    U lo, hi;
    __asm__("smull %0,%1,%2,%3\n\tsmlal %0,%1,%4,%5\n\tsmlal %0,%1,%6,%7"
            : "=&r"(lo), "=&r"(hi)
            : "r"(a[0]), "r"(b[0]), "r"(a[1]), "r"(b[3]), "r"(a[2]), "r"(b[6]));
    return (S)((lo >> 12) | (hi << 20));
}

// The temporary allows an in-place multiply. A fourth row adds translation.
static void product(S *dst, const S *a, const S *b, int rows)
{
    S t[12];
    for (int i = 0; i < rows; i++)
        for (int j = 0; j < 3; j++)
            t[3*i+j] = (U)dot(a+3*i, b+j) + (i == 3 ? (U)b[9+j] : 0u);
    for (int i = 0; i < 3*rows; i++) dst[i] = t[i];
}

static inline void copy(S *d, const S *s, int n)
{
    while (n--) *d++ = *s++;
}

void clear(void) { slots = live = armed = hit = 0; }
void mix(void) { live = armed = hit = 0; }

void invalidate(U i)
{
    slots &= ~(1u << (i & 31));
    mix();
}

void select_slot(U i, const S *a)
{
    hit = i < 32 && (slots & (1u << i)) ? i+1 : 0;
    factor = a;
}

// This SDK routine sets projection to identity before reading the clip matrix.
int clip(S *out)
{
    if (!hit) return 0;
    S p[12];
    product(p, factor, stack[hit-1].p, 4);
    for (int i = 0; i < 4; i++) {
        copy(out+4*i, p+3*i, 3);
        out[4*i+3] = i == 3 ? 4096 : 0;
    }
    return 1;
}

int direction(S *out)
{
    if (!hit) return 0;
    product(out, factor+12, stack[hit-1].v, 3);
    hit = 0;
    return 1;
}

void observe(U op, const S *a, U n, U caller)
{
    // Start only at the known SDK mode change followed by its identity,
    // lighting, material, transform and texture setup packet.
    if (op == 0x10 && caller == 0x02032fe8 && n == 1 && *a == 2) {
        clear();
        armed = 1;
        return;
    }
    if (armed) {
        clear();
        if (op != 0x15 || caller != 0x02032ff8 || n != 32 ||
            (U)a[0] != 0x32323232 || a[5] != 0x60293130 ||
            a[10] != 0x33333333 || a[15] != 0x2a1b19) return;
        for (int i = 0; i < 12; i++)
            if (a[16+i] != identity[i]) return;
        if (a[28] != 4096 || a[29] != 4096 || a[30] != 4096) return;
        copy(current.p, identity, 12);
        copy(current.v, identity, 9);
        live = 1;
        return;
    }
    if (!live && !slots) return;

    // Only a known slot can restore a valid current transform.
    if (op == 0x14 && n == 1 && (U)*a < 32) {
        live = (slots >> *a) & 1;
        if (live) current = stack[*a];
        return;
    }
    if (op == 0x13 && n == 1 && (U)*a < 32) {
        slots &= ~(1u << *a);
        if (live) {
            stack[*a] = current;
            slots |= 1u << *a;
        }
        return;
    }
    if (!live) {
        clear();
        return;
    }
    if (op == 0x19 && n == 12) {
        product(current.p, a, current.p, 4);
        product(current.v, a, current.v, 3);
        return;
    }
    if (op == 0x1a && n == 9) {
        product(current.p, a, current.p, 3);
        product(current.v, a, current.v, 3);
        return;
    }
    // Translation and scale affect only the position matrix.
    if (op == 0x1c && n == 3) {
        S t[3];
        for (int j = 0; j < 3; j++)
            t[j] = (U)current.p[9+j] + (U)dot(a, current.p+j);
        copy(current.p+9, t, 3);
        return;
    }
    if (op == 0x1b && n == 3) {
        for (int i = 0; i < 9; i++)
            current.p[i] = (S)(((long long)a[i/3] * current.p[i]) >> 12);
        return;
    }
    clear();
}

// The freestanding compiler emits this call for aligned, whole Pair copies.
void *memcpy(void *d, const void *s, unsigned n)
{
    copy(d, s, n/4);
    return d;
}
