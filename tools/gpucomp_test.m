// Checks the GPU conversion and compression without an adapter (raw formats against the CPU reference byte for byte,
// compressed formats by decoding): every pixel must decode to what the source
// says (within the format's tolerance), the stream must end the way the chip needs, and the size must stay close to what
// the CPU encoder makes (plus a restart of each run at every piece). Run with `make gpu-test`.
#include "../engine.m"

// ---- The CPU versions of the conversions and encoders. The app no longer has them; they are the reference the GPU is held to. ----
static inline uint8x8_t sc8(uint8x8_t v, uint8x8_t g) { return vrshrn_n_u16(vmull_u8(v, g), 8); }

static inline uint8x16_t sc16(uint8x16_t v, uint8x8_t g) { return vcombine_u8(sc8(vget_low_u8(v), g), sc8(vget_high_u8(v), g)); }

static const uint8_t bm[4][4] = {{0,8,2,10},{12,4,14,6},{3,11,1,9},{15,7,13,5}};

static uint8_t bay5[4][8], bay6[4][8];

static void init_dither(void) {
    for (int y = 0; y < 4; y++) for (int x = 0; x < 8; x++) { bay5[y][x] = bm[y][x & 3] / 2; bay6[y][x] = bm[y][x & 3] / 4; }
}

static void convert(const uint8_t *src, size_t stride, uint8_t *dst) {
    for (unsigned y = 0; y < H; y++) {
        const uint8_t *s = src + y * stride;
        uint8_t *d = dst + (size_t)y * W * bpp;
        unsigned x = 0;
        if (bpp == 2) {
            uint16_t *o = (uint16_t *)d;
            for (; x + 8 <= W; x += 8) {
                uint8x8x4_t p = vld4_u8(s + x * 4);          // B G R A
                if (tint_on) { p.val[0] = sc8(p.val[0], vdup_n_u8(tint_b)); p.val[1] = sc8(p.val[1], vdup_n_u8(tint_g)); p.val[2] = sc8(p.val[2], vdup_n_u8(tint_r)); }
                if (dither) {                                  // 4x4 ordered dither before truncation
                    uint8x8_t n5 = vld1_u8(bay5[y & 3]), n6 = vld1_u8(bay6[y & 3]);
                    p.val[0] = vqadd_u8(p.val[0], n5); p.val[1] = vqadd_u8(p.val[1], n6); p.val[2] = vqadd_u8(p.val[2], n5);
                }
                uint16x8_t r = vshll_n_u8(p.val[2], 8), g = vshll_n_u8(p.val[1], 8), b = vshll_n_u8(p.val[0], 8);
                uint16x8_t v = vsriq_n_u16(r, g, 5);
                v = vsriq_n_u16(v, b, 11);
                vst1q_u16(o + x, v);
            }
            for (; x < W; x++) o[x] = ((s[x*4+2] & 0xf8) << 8) | ((s[x*4+1] & 0xfc) << 3) | (s[x*4] >> 3);
            continue;
        }
        for (; x + 16 <= W; x += 16) {
            uint8x16x4_t p = vld4q_u8(s + x * 4);
            if (tint_on) { p.val[0] = sc16(p.val[0], vdup_n_u8(tint_b)); p.val[1] = sc16(p.val[1], vdup_n_u8(tint_g)); p.val[2] = sc16(p.val[2], vdup_n_u8(tint_r)); }
            uint8x16x3_t o = {{p.val[0], p.val[1], p.val[2]}};
            vst3q_u8(d + x * 3, o);
        }
        for (; x < W; x++) { d[x * 3] = s[x * 4]; d[x * 3 + 1] = s[x * 4 + 1]; d[x * 3 + 2] = s[x * 4 + 2]; }
    }
    uint64_t *q = (uint64_t *)dst;
    size_t n = frame_bytes / 8;
    for (size_t i = 0; i < n; i++) q[i] = (q[i] >> 32) | (q[i] << 32);
}

static const uint8_t row_nudge[4] = {0, 4, 2, 6};

static void block_row(uint16_t *line, unsigned w, unsigned b) {
    for (unsigned x = 0; x < w; x += b) {
        unsigned e = x + b < w ? b : w - x, r = 0, g = 0, bl = 0;
        for (unsigned i = 0; i < e; i++) { uint16_t p = line[x + i]; r += p >> 10; g += p >> 5 & 31; bl += p & 31; }
        uint16_t avg = (uint16_t)((r / e) << 10 | (g / e) << 5 | (bl / e));
        for (unsigned i = 0; i < e; i++) line[x + i] = avg;
    }
}

static unsigned put_row(uint16_t *o, unsigned n, const uint16_t *line, unsigned *prun, uint16_t *pfirst, uint16_t *pprev, uint16_t mask) {
    unsigned run = *prun, x = 0;
    uint16_t first = *pfirst, prev = *pprev;
        while (x < W) {
            if (run) {
                uint64_t first4 = first * 0x0001000100010001ull;
                while (x + 4 <= W) {                    // fast path through long runs
                    uint64_t four; memcpy(&four, line + x, 8);
                    if (four != first4) break;          // exact only: near matches go through the gravity check below
                    run += 4; x += 4; prev = first;
                }
                if (x >= W) break;
                // gravity: a pixel that matches only under the mask but equals the pixel before it exactly is a new flat color
                if (!((line[x] ^ first) & mask) && !(line[x] != first && line[x] == prev)) { prev = line[x]; run++; x++; continue; }
                n = put_run(o, n, first, run);
            }
            first = line[x++]; run = 1; prev = first;
        }
    *prun = run; *pfirst = first; *pprev = prev;
    return n;
}

static unsigned encode(const uint8_t *src, size_t stride, uint8_t *dst) {
    static uint16_t line[1920 + 8];
    uint16_t *o = (uint16_t *)dst;
    unsigned n = 0, run = 0;
    uint16_t first = 0, prev = 0, mask = match_mask[level];
    unsigned share = row_cap / H;
    int credit = (int)(row_cap / 4);            // a little in hand for the first rows
    for (unsigned y = 0; y < H; y++) {
        const uint8_t *s = src + y * stride;
        unsigned x = 0;
        uint8_t nudge = row_dither ? row_nudge[y & 3] : 0;
        uint8x8_t nv = vdup_n_u8(nudge);
        for (; x + 8 <= W; x += 8) {                    // BGRA -> 0RRRRRGGGGGBBBBB
            uint8x8x4_t p = vld4_u8(s + x * 4);
            if (tint_on) { p.val[0] = sc8(p.val[0], vdup_n_u8(tint_b)); p.val[1] = sc8(p.val[1], vdup_n_u8(tint_g)); p.val[2] = sc8(p.val[2], vdup_n_u8(tint_r)); }
            p.val[0] = vqadd_u8(p.val[0], nv); p.val[1] = vqadd_u8(p.val[1], nv); p.val[2] = vqadd_u8(p.val[2], nv);
            uint16x8_t v = vshrq_n_u16(vshll_n_u8(p.val[2], 8), 1);
            v = vsriq_n_u16(v, vshll_n_u8(p.val[1], 8), 6);
            v = vsriq_n_u16(v, vshll_n_u8(p.val[0], 8), 11);
            vst1q_u16(line + x, v);
        }
        for (; x < W; x++) line[x] = ((s[x*4+2] >> 3) << 10) | ((s[x*4+1] >> 3) << 5) | (s[x*4] >> 3);
        unsigned n0 = n, run0 = run; uint16_t first0 = first, prev0 = prev;
        n = put_row(o, n, line, &run, &first, &prev, mask);
        for (unsigned b = 4; row_cap && b <= 16 && (int)(n - n0) * 2 > credit; b *= 2) {       // over budget: redo the row coarser
            block_row(line, W, b);
            n = n0; run = run0; first = first0; prev = prev0;
            n = put_row(o, n, line, &run, &first, &prev, mask);
        }
        credit += (int)share - (int)(n - n0) * 2;
        if (credit > (int)(row_cap / 4)) credit = (int)(row_cap / 4);
    }
    if (run) n = put_run_end(o, n, first, run);
    unsigned size = finish_stream(o, n);
    if (size > size_high && level < 3) level++;
    else if (size < size_low && level > 0) level--;
    return size;
}

static void block_row24(uint32_t *line, unsigned w, unsigned b) {
    for (unsigned x = 0; x < w; x += b) {
        unsigned e = x + b < w ? b : w - x, c0 = 0, c1 = 0, c2 = 0;
        for (unsigned i = 0; i < e; i++) { uint32_t p = line[x + i]; c0 += p & 255; c1 += p >> 8 & 255; c2 += p >> 16 & 255; }
        uint32_t avg = c0 / e | (c1 / e) << 8 | (c2 / e & 0xfe) << 16;
        for (unsigned i = 0; i < e; i++) line[x + i] = avg;
    }
}

static unsigned encode24(const uint8_t *src, size_t stride, uint8_t *dst) {
    static uint32_t line[1920 + 8];
    unsigned n = 0, run = 0;
    uint32_t first = 0, prev = 0;
    uint32_t ch = (0xffu << tol_bits) & 0xff, M = ch | ch << 8 | ch << 16;
    unsigned share = row_cap / H;
    int credit = (int)(row_cap / 4);
    for (unsigned y = 0; y < H; y++) {
        const uint8_t *s = src + y * stride;
        unsigned x = 0;
        for (; x + 8 <= W; x += 8) {                    // BGRA -> B | G<<8 | (R & 0xfe)<<16
            uint8x8x4_t p = vld4_u8(s + x * 4);
            if (tint_on) { p.val[0] = sc8(p.val[0], vdup_n_u8(tint_b)); p.val[1] = sc8(p.val[1], vdup_n_u8(tint_g)); p.val[2] = sc8(p.val[2], vdup_n_u8(tint_r)); }
            p.val[2] = vand_u8(p.val[2], vdup_n_u8(0xfe)); p.val[3] = vdup_n_u8(0);
            vst4_u8((uint8_t *)(line + x), p);
        }
        for (; x < W; x++) line[x] = s[x*4] | (s[x*4+1] << 8) | ((s[x*4+2] & 0xfe) << 16);
        x = 0;
        unsigned n0 = n, run0 = run, b = 4; uint32_t first0 = first, prev0 = prev;
    again:
        while (x < W) {
            if (run) {
                uint64_t first2 = ((uint64_t)first << 32) | first;
                while (x + 2 <= W) {
                    uint64_t two; memcpy(&two, line + x, 8);
                    if (two != first2) break;
                    run += 2; x += 2; prev = first;
                }
                if (x >= W) break;
                if (!((line[x] ^ first) & M) && !(line[x] != first && line[x] == prev)) { prev = line[x]; run++; x++; continue; }
                n = put_run24(dst, n, first, run);
            }
            first = line[x++]; run = 1; prev = first;
        }
        if (row_cap && b <= 16 && (int)(n - n0) > credit) {          // over budget: redo the row coarser (as in the 16-bit mode)
            block_row24(line, W, b); b *= 2;
            n = n0; run = run0; first = first0; prev = prev0; x = 0;
            goto again;
        }
        credit += (int)share - (int)(n - n0);
        if (credit > (int)(row_cap / 4)) credit = (int)(row_cap / 4);
    }
    if (run) n = put_run24_end(dst, n, first, run);
    return finish_stream24(dst, n);
}


static CVPixelBufferRef picture(int kind, unsigned w, unsigned h) {
    CVPixelBufferRef pb;
    NSDictionary *a = @{(id)kCVPixelBufferIOSurfacePropertiesKey: @{}, (id)kCVPixelBufferMetalCompatibilityKey: @YES};
    CVPixelBufferCreate(NULL, w, h, kCVPixelFormatType_32BGRA, (__bridge CFDictionaryRef)a, &pb);
    CVPixelBufferLockBaseAddress(pb, 0);
    uint8_t *b = CVPixelBufferGetBaseAddress(pb); size_t st = CVPixelBufferGetBytesPerRow(pb); uint32_t r = 12345;
    for (unsigned y = 0; y < h; y++) for (unsigned x = 0; x < w; x++) {
        uint8_t *p = b + y * st + x * 4; r = r * 1103515245 + 12345;
        if (kind == 0) { int text = (y / 16) % 3 == 0 && x > 100 && x < w * 2 / 3 && (r >> 16) % 3 == 0; uint8_t v = text ? 30 : (x / 320 + y / 270) % 2 ? 235 : 60; p[0] = v; p[1] = v; p[2] = text ? v : v + 10; }
        else if (kind == 1) { p[0] = x * 255 / w; p[1] = y * 255 / h; p[2] = (x + y) * 255 / (w + h); }
        else if (kind == 2) { p[0] = r >> 8; p[1] = r >> 16; p[2] = r >> 24; }
        else { p[0] = p[1] = p[2] = 0; }                                     // one flat color: a whole frame in a few runs
        p[3] = 255;
    }
    CVPixelBufferUnlockBaseAddress(pb, 0);
    return pb;
}
// Undo the dword swap and read the units. Returns the pixels produced; *ends_literal says whether the unit that
// completed the picture was a literal pixel, which the chip requires.
static unsigned decode24(const uint8_t *s, unsigned len, uint32_t *px, unsigned maxpx, int *ends_literal) {
    uint8_t *t = malloc(len + 8); memcpy(t, s, len);
    for (unsigned i = 0; i + 8 <= len; i += 8) { uint32_t a, b; memcpy(&a, t + i, 4); memcpy(&b, t + i + 4, 4); memcpy(t + i, &b, 4); memcpy(t + i + 4, &a, 4); }
    unsigned n = 0; uint32_t prev = 0; *ends_literal = 0;
    for (unsigned i = 0; i + 3 <= len && n < maxpx; i += 3) {
        if (t[i + 2] & 0x80) { prev = t[i] | t[i + 1] << 8 | (uint32_t)(t[i + 2] & 0x7f) << 17; px[n++] = prev; *ends_literal = 1; }
        else { unsigned c = t[i] | t[i + 1] << 8 | t[i + 2] << 16; while (c-- && n < maxpx) px[n++] = prev; *ends_literal = 0; }
    }
    free(t);
    return n;
}

// ---- compressed 15-bit (USB 2.0) ----
static unsigned decode15(const uint8_t *s, unsigned len, uint16_t *px, unsigned maxpx, int *ends_literal) {
    uint8_t *t = malloc(len + 8); memcpy(t, s, len);
    for (unsigned i = 0; i + 8 <= len; i += 8) { uint32_t a, b; memcpy(&a, t + i, 4); memcpy(&b, t + i + 4, 4); memcpy(t + i, &b, 4); memcpy(t + i + 4, &a, 4); }
    unsigned n = 0; uint16_t prev = 0; *ends_literal = 0;
    for (unsigned i = 0; i + 2 <= len && n < maxpx; i += 2) {
        unsigned u = t[i] | t[i + 1] << 8;
        if (u & 0x8000) { prev = u & 0x7fff; px[n++] = prev; *ends_literal = 1; }
        else { while (u-- && n < maxpx) px[n++] = prev; *ends_literal = 0; }
    }
    free(t);
    return n;
}
static int test15(void) {
    const unsigned sizes[][2] = {{1280, 720}, {800, 600}, {1920, 1080}, {1366, 768}, {1000, 600}};
    const char *names[] = {"desktop", "gradient", "noise", "flat"};
    int bad = 0, cases = 0;
    for (int s = 0; s < 5; s++) {
        W = sizes[s][0]; H = sizes[s][1]; compressed = 1; comp24 = 0; bpp = 2; frame_bytes = W * H * 2;
        for (int i = 0; i < NBUF; i++) posix_memalign((void **)&bufs[i], 16384, ((size_t)W * H * 3 + 16 + 16383) & ~(size_t)16383);
        if (!gpu_setup()) { printf("gpucomp_test: no usable GPU\n"); return 1; }
        uint16_t *px = malloc((size_t)W * H * 2), *cp = malloc((size_t)W * H * 2);
        for (int k = 0; k < 4; k++) for (int budget = 0; budget < 2; budget++) for (int tint = 0; tint < 2; tint++) {
            tint_on = tint; tint_r = 255; tint_g = 204; tint_b = 140; row_cap = budget ? W * H / 2 : 0; row_dither = 1;
            for (int lv = 0; lv < (budget ? 1 : 4); lv++) {
                level = lv; size_high = ~0u; size_low = 0;                  // hold the level for the test
                CVPixelBufferRef pb = picture(k, W, H);
                CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
                const uint8_t *src = CVPixelBufferGetBaseAddress(pb); size_t st = CVPixelBufferGetBytesPerRow(pb);
                unsigned cpu = encode(src, st, bufs[0]); int l0;
                unsigned ncpu = decode15(bufs[0], cpu, cp, W * H, &l0);
                level = lv;
                unsigned size = gpu_encode_rows(pb, 1, 2), wrong = 0, differ = 0; int lit;
                unsigned n = size ? decode15(bufs[1], size, px, W * H, &lit) : 0;
                int worst = 0, tol = (1 << (lv == 0 ? 0 : lv == 1 ? 1 : lv == 2 ? 2 : 3)) - 1;
                for (unsigned y = 0; y < H && n == W * H; y++) for (unsigned x = 0; x < W; x++) {
                    const uint8_t *p = src + y * st + x * 4; unsigned c[3] = {p[0], p[1], p[2]}; static const unsigned nz[4] = {0, 4, 2, 6};
                    if (tint) { c[0] = (c[0] * tint_b + 128) >> 8; c[1] = (c[1] * tint_g + 128) >> 8; c[2] = (c[2] * tint_r + 128) >> 8; }
                    for (int q = 0; q < 3; q++) { c[q] += nz[y & 3]; if (c[q] > 255) c[q] = 255; }
                    unsigned want = (c[2] >> 3) << 10 | (c[1] >> 3) << 5 | (c[0] >> 3), got = px[y * W + x];
                    if (!budget) {
                        int d = 0; for (int q = 0; q < 3; q++) { int e = abs((int)(got >> (q * 5) & 31) - (int)(want >> (q * 5) & 31)); if (e > d) d = e; }
                        if (d > worst) worst = d; if (d > tol) wrong++;
                    } else if (ncpu == W * H) {                              // with a budget both coarsen alike: compare with the CPU's picture
                        int d = 0; for (int q = 0; q < 3; q++) { int e = abs((int)(got >> (q * 5) & 31) - (int)(cp[y * W + x] >> (q * 5) & 31)); if (e > d) d = e; }
                        if (d > worst) worst = d; if (d > 7) differ++;
                    }
                }
                CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
                int ok = size && n == W * H && lit && !wrong && differ <= W * H / 20 && (budget ? size <= (unsigned)(row_cap * 1.08) + 2 * H * 8 || cpu > row_cap : size <= cpu * 1.03 + H * 12 + 64);
                cases++; if (!ok) bad++;
                printf("%s %ux%u 15-bit %-8s budget=%d tint=%d level=%d: CPU %7u bytes, GPU %7u, pixels %u/%u, worst error %d, wrong %u, differs-from-CPU %u\n", ok ? "ok  " : "FAIL", W, H, names[k], budget, tint, lv, cpu, size, n, W * H, worst, wrong, differ);
                CVPixelBufferRelease(pb);
            }
        }
        free(px); free(cp); gpu_teardown(); for (int i = 0; i < NBUF; i++) { free(bufs[i]); bufs[i] = NULL; }
    }
    printf("15-bit: %d of %d cases passed\n", cases - bad, cases);
    return bad;
}

// ---- raw formats: the GPU must match the CPU reference byte for byte ----
static int test_raw(void) {
    const unsigned sizes[][2] = {{1920, 1080}, {1280, 720}, {800, 600}};
    const char *names[] = {"desktop", "gradient", "noise"};
    int bad = 0, cases = 0;
    for (int s = 0; s < 3; s++) {
        W = sizes[s][0]; H = sizes[s][1]; compressed = comp24 = 0;
        for (int f = 0; f < 3; f++) {                              // 24-bit, 16-bit dithered, 16-bit
            bpp = f == 0 ? 3 : 2; dither = f == 1; frame_bytes = W * H * bpp;
            for (int i = 0; i < NBUF; i++) posix_memalign((void **)&bufs[i], 16384, ((size_t)W * H * 3 + 16 + 16383) & ~(size_t)16383);
            init_dither();
            if (!gpu_setup()) { printf("gpucomp_test: no usable GPU\n"); return 1; }
            for (int k = 0; k < 3; k++) for (int tint = 0; tint < 2; tint++) {
                tint_on = tint; tint_r = 255; tint_g = 204; tint_b = 140;
                CVPixelBufferRef pb = picture(k, W, H);
                CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
                convert(CVPixelBufferGetBaseAddress(pb), CVPixelBufferGetBytesPerRow(pb), bufs[0]);
                CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
                int ok = gpu_convert(pb, 1) && !memcmp(bufs[0], bufs[1], frame_bytes);
                cases++; if (!ok) bad++;
                printf("%s %ux%u raw %-14s %-8s tint=%d\n", ok ? "ok  " : "FAIL", W, H, f == 0 ? "24-bit" : f == 1 ? "16-bit dithered" : "16-bit", names[k], tint);
                CVPixelBufferRelease(pb);
            }
            gpu_teardown(); for (int i = 0; i < NBUF; i++) { free(bufs[i]); bufs[i] = NULL; }
        }
    }
    printf("raw: %d of %d cases passed\n", cases - bad, cases);
    return bad;
}

// ---- compressed 24-bit with a byte budget (USB 2.0 link) ----
// With a budget the GPU and CPU pictures can differ in a few percent of the pixels: the CPU counts the end of the previous row's
// last run against the next row, so a few rows pick another detail level, and its scalar tail (the last W % 8 pixels of a row)
// misses the tint. The GPU counts every row exactly.
static int test24budget(void) {
    const unsigned sizes[][2] = {{1280, 720}, {1920, 1080}, {1366, 768}};
    const char *names[] = {"desktop", "gradient", "noise", "flat"};
    int bad = 0, cases = 0;
    for (int s = 0; s < 3; s++) {
        W = sizes[s][0]; H = sizes[s][1]; compressed = comp24 = 1; bpp = 2; frame_bytes = W * H * 2;
        for (int i = 0; i < NBUF; i++) posix_memalign((void **)&bufs[i], 16384, ((size_t)W * H * 3 + 16 + 16383) & ~(size_t)16383);
        if (!gpu_setup()) { printf("gpucomp_test: no usable GPU\n"); return 1; }
        uint32_t *px = malloc((size_t)W * H * 4), *cp = malloc((size_t)W * H * 4);
        for (int k = 0; k < 4; k++) for (int tint = 0; tint < 2; tint++) {
            tint_on = tint; tint_r = 255; tint_g = 204; tint_b = 140; row_cap = W * H / 2;
            CVPixelBufferRef pb = picture(k, W, H);
            CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
            unsigned cpu = encode24(CVPixelBufferGetBaseAddress(pb), CVPixelBufferGetBytesPerRow(pb), bufs[0]); int l0, lit;
            unsigned ncpu = decode24(bufs[0], cpu, cp, W * H, &l0);
            CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
            unsigned size = gpu_encode_rows(pb, 1, 3), differ = 0;
            unsigned n = size ? decode24(bufs[1], size, px, W * H, &lit) : 0;
            for (unsigned i = 0; i < W * H && n == W * H && ncpu == W * H; i++) {
                int d = 0; for (int q = 0; q < 3; q++) { int e = abs((int)(px[i] >> (q * 8) & 255) - (int)(cp[i] >> (q * 8) & 255)); if (e > d) d = e; }
                if (d > 8) differ++;
            }
            int ok = size && n == W * H && lit && differ <= W * H / 20 && size <= cpu * 1.03 + H * 12 + 64;
            cases++; if (!ok) bad++;
            printf("%s %ux%u 24-bit budget %-8s tint=%d: CPU %7u bytes, GPU %7u, pixels %u/%u, differs-from-CPU %u\n", ok ? "ok  " : "FAIL", W, H, names[k], tint, cpu, size, n, W * H, differ);
            CVPixelBufferRelease(pb);
        }
        free(px); free(cp); row_cap = 0; gpu_teardown(); for (int i = 0; i < NBUF; i++) { free(bufs[i]); bufs[i] = NULL; }
    }
    printf("24-bit with budget: %d of %d cases passed\n", cases - bad, cases);
    return bad;
}
int main(void) { @autoreleasepool {
    init_dither();
    const unsigned sizes[][2] = {{1920, 1080}, {1280, 720}, {1366, 768}, {800, 600}};
    const char *names[] = {"desktop", "gradient", "noise", "flat"};
    int bad = 0, cases = 0;
    for (int s = 0; s < 4; s++) {
        W = sizes[s][0]; H = sizes[s][1]; compressed = comp24 = 1; bpp = 2; frame_bytes = W * H * 2; row_cap = 0;
        for (int i = 0; i < NBUF; i++) posix_memalign((void **)&bufs[i], 16384, ((size_t)W * H * 3 + 16 + 16383) & ~(size_t)16383);
        if (!gpu_setup()) { printf("gpucomp_test: no usable GPU\n"); return 2; }
        uint32_t *px = malloc((size_t)W * H * 4);
        for (int k = 0; k < 4; k++) for (int tint = 0; tint < 2; tint++) {
            tint_on = tint; tint_r = 255; tint_g = 204; tint_b = 140;
            CVPixelBufferRef pb = picture(k, W, H);
            CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
            const uint8_t *src = CVPixelBufferGetBaseAddress(pb); size_t st = CVPixelBufferGetBytesPerRow(pb);
            unsigned cpu = encode24(src, st, bufs[0]);
            unsigned size = gpu_encode24(pb, 1), wrong = 0; int worst = 0, lit;
            unsigned n = size ? decode24(bufs[1], size, px, W * H, &lit) : 0;
            for (unsigned y = 0; y < H && n == W * H; y++) for (unsigned x = 0; x < W; x++) {
                const uint8_t *p = src + y * st + x * 4; uint8_t c[3] = {p[0], p[1], p[2]};
                if (tint) { c[0] = (c[0] * tint_b + 128) >> 8; c[1] = (c[1] * tint_g + 128) >> 8; c[2] = (c[2] * tint_r + 128) >> 8; }
                uint32_t want = c[0] | c[1] << 8 | (uint32_t)(c[2] & 0xfe) << 16, got = px[y * W + x];
                int d = 0; for (int q = 0; q < 3; q++) { int e = abs((int)(got >> (q * 8) & 255) - (int)(want >> (q * 8) & 255)); if (e > d) d = e; }
                if (d > worst) worst = d; if (d > 3) wrong++;
            }
            CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
            int ok = size && n == W * H && !wrong && lit && size <= cpu * 1.02 + ((W + RLE_PIECE - 1) / RLE_PIECE) * H * 6 + 16;   // a run restarts at each piece: one more literal and count
            cases++; if (!ok) bad++;
            printf("%s %ux%u %-8s tint=%d: CPU %7u bytes, GPU %7u, pixels %u/%u, worst error %d, wrong %u, ends on literal %d\n", ok ? "ok  " : "FAIL", W, H, names[k], tint, cpu, size, n, W * H, worst, wrong, size ? lit : 0);
            CVPixelBufferRelease(pb);
        }
        free(px); gpu_teardown(); for (int i = 0; i < NBUF; i++) { free(bufs[i]); bufs[i] = NULL; }
    }
    printf("%d of %d cases passed\n", cases - bad, cases);
    bad += test15();
    bad += test_raw();
    bad += test24budget();
    return bad != 0;
} }
