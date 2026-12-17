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
    return bad != 0;
} }
