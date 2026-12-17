// Checks the GPU compression of compressed 24-bit frames without an adapter: every pixel must decode to what the source
// says (within the format's tolerance), the stream must end the way the chip needs, and the size must stay close to what
// the CPU encoder makes (plus a restart of each run at every piece). Run with `make gpu-test`.
#include "../engine.m"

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
    const unsigned sizes[][2] = {{1280, 720}, {800, 600}, {1920, 1080}};
    const char *names[] = {"desktop", "gradient", "noise", "flat"};
    int bad = 0, cases = 0;
    for (int s = 0; s < 3; s++) {
        W = sizes[s][0]; H = sizes[s][1]; compressed = 1; comp24 = 0; bpp = 2; frame_bytes = W * H * 2;
        for (int i = 0; i < NBUF; i++) posix_memalign((void **)&bufs[i], 16384, ((size_t)W * H * 3 + 16 + 16383) & ~(size_t)16383);
        gpu_wanted = 1;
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
                unsigned size = gpu_encode15(pb, 1), wrong = 0, differ = 0; int lit;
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
                int ok = size && n == W * H && lit && !wrong && differ <= W * H / 50 && (budget ? size <= (unsigned)(row_cap * 1.08) + 2 * H * 8 || cpu > row_cap : size <= cpu * 1.03 + H * 12 + 64);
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
int main(void) { @autoreleasepool {
    init_dither();
    const unsigned sizes[][2] = {{1920, 1080}, {1280, 720}, {1366, 768}, {800, 600}};
    const char *names[] = {"desktop", "gradient", "noise", "flat"};
    int bad = 0, cases = 0;
    for (int s = 0; s < 4; s++) {
        W = sizes[s][0]; H = sizes[s][1]; compressed = comp24 = 1; bpp = 2; frame_bytes = W * H * 2; row_cap = 0;
        for (int i = 0; i < NBUF; i++) posix_memalign((void **)&bufs[i], 16384, ((size_t)W * H * 3 + 16 + 16383) & ~(size_t)16383);
        gpu_wanted = 1;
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
    return bad != 0;
} }
