// What a save state's load makes of the geometry engine's register-file words: ss9.c (gx_replay) and its check, sim/gpu3d/tb_geom.cpp --swords

// VIEWPORT's parameter from words 167h-16Ah. Two forms: {x0, 191 - y1, width, height} (0.6.0's), and with the height negative
// {x0, 192 - y0, width, -height} (gpu3d_gxfin's, gpu3d_gxeng LFU). A height of 256 is 0 in both, and the other words are then the same
static __inline__ u32 gxw_viewport(const u32* w)
{
    u32 x0 = w[0], h = w[3], y1 = 191 - w[1];
#ifndef GXW_VP_MUT                      // (mutant: the new words read as the old ones)
    if (h >> 16) { h = -h & 0x1FFFF; y1 += h; }     // (a negative word of 32 bits, or of 17: gpu3d_gxeng NALU's)
#endif
    return (x0 & 255) | ((y1 - h + 1) & 255) << 8 | ((x0 + w[2] - 1) & 255) << 16 | (y1 & 255) << 24;
}
