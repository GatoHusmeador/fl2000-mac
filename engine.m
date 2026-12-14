// FL2000 engine: bring-up of an FL2000 + IT66121 adapter, a virtual display, ScreenCaptureKit
// capture and libusb streaming. See engine.h.
//
// Released under GPL-2.0 (see LICENSE). Thanks to github.com/FrescoLogic/FL2000 and github.com/klogg/fl2000_drm (both GPL-2.0).
// No code or binaries from the vendor's drivers are used or included.
//
// Never touches: 0x8000 (read-to-clear status), the SPI/EEPROM bits in CTRL2 (0x8064) and
// CTRL3 (0x8088), or any HDCP/DDC registers. Output is DVI signalling (no infoframes, no audio).
#include "engine.h"
#include <libusb.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <pthread.h>
#include <arm_neon.h>
#include <mach/mach_time.h>
#include <mach/mach.h>
#include <mach/thread_policy.h>
#import <Foundation/Foundation.h>
#import <objc/message.h>
#import <dlfcn.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <Metal/Metal.h>

static int verbose = 0;
static int io_err = 0;                 // set on any failed register access
static libusb_device_handle *h;
static libusb_context *ctx;

// ---------------- FL2000 registers (vendor control transfers) ----------------
#define R_I2C_SC 0x8020
#define R_I2C_RD 0x8024
#define R_I2C_WR 0x8028
#define R_PLL 0x802C
#define R_ACLK 0x803C
#define R_RST 0x8048
#define R_PXCLK 0x8004
#define R_HS1 0x8008
#define R_HS2 0x800C
#define R_VS1 0x8010
#define R_VS2 0x8014
#define R_CTRL3 0x8088
#define R_USB_LPM 0x0070
#define R_USB_CTRL 0x0078

static uint32_t fl_rd(uint16_t reg) {
    if (io_err) return 0;
    unsigned char b[4];
    int r = libusb_control_transfer(h, 0xC0, 0x40, 0, reg, b, 4, 1000);
    if (r != 4) { fprintf(stderr, "read 0x%04x failed (%d)\n", reg, r); io_err = 1; return 0; }
    return b[0] | b[1] << 8 | b[2] << 16 | (uint32_t)b[3] << 24;
}
static void fl_wr(uint16_t reg, uint32_t v) {
    if (io_err) return;
    if (verbose) printf("    W 0x%04x <- 0x%08x\n", reg, v);
    unsigned char b[4] = {v, v >> 8, v >> 16, v >> 24};
    int r = libusb_control_transfer(h, 0x40, 0x41, 0, reg, b, 4, 1000);
    if (r != 4) { fprintf(stderr, "write 0x%04x failed (%d)\n", reg, r); io_err = 1; }
}
static void fl_upd(uint16_t reg, uint32_t mask, uint32_t val) {
    uint32_t cur = fl_rd(reg);
    fl_wr(reg, (cur & ~mask) | (val & mask));
}

// ---------------- I2C to the bridge through the FL2000 command engine ----------------
#define SC_DONE (1u << 31)
#define SC_STATUS (0xFu << 24)
#define SC_DETECT_BITS ((1u << 28) | (1u << 30))
#define BRIDGE 0x4c

static uint32_t i2c_dword(int read, unsigned off, uint32_t data) {
    if (!read) fl_wr(R_I2C_WR, data);
    uint32_t cmd = SC_DETECT_BITS | BRIDGE | (read ? 1u << 7 : 0) | (off << 8);
    uint32_t st = 0;
    fl_wr(R_I2C_SC, cmd);
    for (int i = 0; i < 200 && !io_err; i++) {
        usleep(5000);
        st = fl_rd(R_I2C_SC);
        if (st & SC_DONE) break;
    }
    if (io_err) return 0;
    if (!(st & SC_DONE) || (st & SC_STATUS)) { fprintf(stderr, "i2c off 0x%02x failed, status 0x%08x\n", off, st); io_err = 1; return 0; }
    return read ? fl_rd(R_I2C_RD) : 0;
}
// The adapter carries a small USB drive with its installers. macOS mounts it, so eject it.
static NSData *run_tool(NSArray *args) {
    NSTask *t = [[NSTask alloc] init]; t.executableURL = [NSURL fileURLWithPath:@"/usr/sbin/diskutil"]; t.arguments = args;
    NSPipe *p = [NSPipe pipe]; t.standardOutput = p; t.standardError = [NSPipe pipe];
    if (![t launchAndReturnError:nil]) return nil;
    NSData *d = [p.fileHandleForReading readDataToEndOfFile]; [t waitUntilExit];
    return t.terminationStatus ? nil : d;
}
static void hide_drive(void) {
    NSData *d = run_tool(@[@"info", @"-plist", @"/Volumes/DRIVER"]);
    if (!d) return;                                          // not mounted
    NSDictionary *i = [NSPropertyListSerialization propertyListWithData:d options:0 format:NULL error:nil];
    if (![i[@"BusProtocol"] isEqual:@"USB"] || [i[@"TotalSize"] unsignedLongLongValue] > (32ull << 20) || !i[@"DeviceIdentifier"]) return;
    printf("adapter's installer drive: %s\n", run_tool(@[@"eject", i[@"DeviceIdentifier"]]) ? "ejected" : "could not eject"); fflush(stdout);
}

// ---------------- EDID: the monitor's identity block, read through the adapter ----------------
static struct { int valid; char name[16]; unsigned vendor, product, serial, mm_w, mm_h, pref_w, pref_h; double prim[8]; } edid;
// Experiment (FL_DDC_PROBE): read-only DDC/CI query, VCP 0x60 (current input), to the monitor at 0x37 through the bridge.
// Sends the request as a register write (offset 0x51 = DDC/CI host address, then 0x82 0x01 0x60 checksum), then reads back.
static int ddc37_dword(unsigned off, uint32_t *out);
static int ddc_dword(unsigned off, uint32_t *out);
// Write the DDC command byte (0x15) in the bridge's DDC block.
static void ddc_cmd(uint8_t cmd) {
    i2c_dword(0, 0x14, (uint32_t)cmd << 8);             // segment 0 in byte 0x14, command in byte 0x15
}
// Bridge register read at any offset: the engine reads aligned dwords, so take the byte out of the aligned one.
static uint8_t ddc_rd(unsigned reg) { return (i2c_dword(1, reg & ~3u, 0) >> ((reg & 3) * 8)) & 0xff; }
// Experiment (FL_DDC_SOFT): drive the bridge's DDC pins by hand (0x10 bits 3..1) and read the wire levels (0x15 bits 7,6).
// Our own I2C master, so there is a real acknowledge bit and messages of any length. Read-only towards the monitor.
static void sw_set(int scl, int sda) { i2c_dword(0, 0x10, 0x91u | 0x08u | (scl ? 4u : 0) | (sda ? 2u : 0)); }
static int sw_sda(void) { return !!(ddc_rd(0x15) & 0x80); }
static int sw_scl(void) { return !!(ddc_rd(0x15) & 0x40); }
static void sw_clock_up(int sda) { sw_set(1, sda); for (int i = 0; i < 20 && !io_err && !sw_scl(); i++) usleep(2000); }
static void sw_start(void) { sw_set(0, 1); sw_clock_up(1); sw_set(1, 0); sw_set(0, 0); }
static void sw_stop(void) { sw_set(0, 0); sw_clock_up(0); sw_set(1, 1); }
static int sw_write(uint8_t v) {                                   // returns 1 if the device acknowledged
    for (int i = 7; i >= 0; i--) { int b = (v >> i) & 1; sw_set(0, b); sw_clock_up(b); sw_set(0, b); }
    sw_set(0, 1); sw_clock_up(1); int ack = !sw_sda(); sw_set(0, 1);
    return ack;
}
static uint8_t sw_read(int more) {
    uint8_t v = 0; sw_set(0, 1);
    for (int i = 0; i < 8; i++) { sw_clock_up(1); v = (uint8_t)((v << 1) | sw_sda()); sw_set(0, 1); }
    sw_set(0, !more); sw_clock_up(!more); sw_set(0, !more);
    return v;
}
static void sw_print(const char *what, const uint8_t *b, int n) {
    printf("ddc soft: %s:", what); for (int i = 0; i < n; i++) printf(" %02x", b[i]); printf("\n"); fflush(stdout);
}
static void soft_ddc(void) {
    uint32_t saved = i2c_dword(1, 0x10, 0);
    printf("ddc soft: saved 0x10..0x13 = %08x\n", saved);
    static const int lv[][2] = {{1, 1}, {1, 0}, {1, 1}, {0, 1}, {1, 1}};
    int good = 1;
    for (int i = 0; i < 5 && good && !io_err; i++) {                // step 1: do the wire levels follow what we drive?
        sw_set(lv[i][0], lv[i][1]);
        int c = sw_scl(), d = sw_sda();
        printf("ddc soft: drive SCL %d SDA %d -> wires SCL %d SDA %d, 0x10..0x13 = %08x, 0x14..0x17 = %08x%s\n", lv[i][0], lv[i][1], c, d,
               i2c_dword(1, 0x10, 0), i2c_dword(1, 0x14, 0), io_err ? " (USB/I2C error)" : ""); fflush(stdout);
        static int bad; if (io_err || c != lv[i][0] || d != lv[i][1]) bad = 1;
        if (i == 4) good = !bad;
    }
    if (good) {                                                     // step 2: EDID header by hand, a known answer
        uint8_t b[8] = {0};
        sw_start(); int a1 = sw_write(0xA0), a2 = sw_write(0x00); sw_start(); int a3 = sw_write(0xA1);
        if (a1 && a3) for (int i = 0; i < 8; i++) b[i] = sw_read(i < 7);
        sw_stop();
        printf("ddc soft: 0x50 acknowledged: write %d, offset %d, read %d\n", a1, a2, a3);
        sw_print("0x50 bytes", b, 8);
        good = a1 && a3 && b[0] == 0 && b[1] == 0xff && b[7] == 0;
    }
    if (good) {                                                     // step 3: DDC/CI Get VCP 0x60 (current input)
        const uint8_t msg[] = {0x51, 0x82, 0x01, 0x60};
        uint8_t cs = 0x6E, r[11] = {0};
        sw_start(); int ack = sw_write(0x6E);
        printf("ddc soft: 0x37 write address acknowledged: %d\n", ack);
        for (int i = 0; i < 4 && ack; i++) { ack = sw_write(msg[i]); cs ^= msg[i]; }
        if (ack) ack = sw_write(cs);
        sw_stop();
        printf("ddc soft: whole request acknowledged: %d\n", ack);
        usleep(60000);
        sw_start(); int ra = sw_write(0x6F);
        if (ra) for (int i = 0; i < 11; i++) r[i] = sw_read(i < 10);
        sw_stop();
        printf("ddc soft: 0x37 read address acknowledged: %d\n", ra);
        sw_print("0x37 reply", r, 11);
    }
    i2c_dword(0, 0x10, saved);                                      // hand the pins back
    printf("ddc soft: restored%s\n", io_err ? " (USB/I2C errors seen)" : "");
}
// Experiment (FL_DDC_CMP): does 0x37 read any differently from an empty address? Each follows the same EDID read.
static void cmp_ddc(void) {
    for (unsigned off = 0; off <= 8; off += 8)
        for (int k = 0; k < 2; k++) {
            unsigned addr = k ? 0x37 : 0x3A;
            uint32_t a = 0, v = 0, st = 0;
            ddc_dword(off, &a);
            fl_wr(R_I2C_SC, SC_DETECT_BITS | addr | (1u << 7) | (0x51u << 8));
            for (int i = 0; i < 100 && !io_err; i++) { usleep(5000); st = fl_rd(R_I2C_SC); if (st & SC_DONE) break; }
            v = fl_rd(R_I2C_RD);
            printf("ddc cmp: after 0x50 off %u (%08x): 0x%02x -> data %08x, status %08x\n", off, a, addr, v, st);
        }
}
static void ddc_probe(void) {
    uint8_t req[4] = {0x82, 0x01, 0x60, 0}; uint8_t cs = 0x6E ^ 0x51;
    for (int i = 0; i < 3; i++) cs ^= req[i];
    req[3] = cs;
    uint32_t d = req[0] | req[1] << 8 | req[2] << 16 | (uint32_t)req[3] << 24;
    fl_wr(R_I2C_WR, d);
    fl_wr(R_I2C_SC, SC_DETECT_BITS | 0x37 | (0u << 7) | (0x51u << 8));
    uint32_t st = 0;
    for (int i = 0; i < 100 && !io_err; i++) { usleep(5000); st = fl_rd(R_I2C_SC); if (st & SC_DONE) break; }
    printf("ddc probe: write status 0x%08x (done %d, error %d)\n", st, !!(st & SC_DONE), !!(st & SC_STATUS));
    // Read the reply through the bridge's own DDC master (IT66121 registers 0x10-0x17, as the Linux driver uses them):
    // host control, header 0x6E (address 0x37, write form), offset 0, 11 bytes, BURST_READ (command 0), then the FIFO.
    // The official driver's sequence (src/fl2000_hdmi.c, fl2000_hdmi_read_edid_table): host control, abort, FIFO clear,
    // then header/offset/count and EDID_READ (command 3), then poll the status and read the FIFO. Header 0x6E = address 0x37.
    for (unsigned t = 0; t < 2 && !io_err; t++) {
        i2c_dword(0, 0x10, 0x01);                           // host control on, header/offset/count cleared
        ddc_cmd(0x0F);                                      // DDC abort (command 0xF)
        usleep(50000);
        ddc_cmd(0x09);                                      // FIFO clear (command 0x9)
        uint32_t hdr = t == 0 ? 0x6Eu : 0xA0u;               // try 0: DDC/CI (0x37); try 1: control, EDID (0x50)
        i2c_dword(0, 0x10, 0x01 | (hdr << 8) | (0x00u << 16) | (11u << 24));
        ddc_cmd(0x03);                                      // segment 0, EDID_READ (command 0x3)
        uint32_t bst = 0;
        for (int i = 0; i < 40 && !io_err; i++) { usleep(5000); bst = ddc_rd(0x16); if (bst & 0x80) break; }
        printf("ddc probe: try %u: status 0x%02x (done %d, nack %d, bus wait %d, arb lost %d, fifo valid %d)\n", t, bst,
               !!(bst & 0x80), !!(bst & 0x20), !!(bst & 0x10), !!(bst & 0x08), !!(bst & 0x01));
        for (int k = 0; k < 3 && !io_err; k++)
            printf("ddc probe: try %u fifo %d: %02x\n", t, k, ddc_rd(0x17));
    }
    // Direct path (the one read_edid uses): read 0x37 at offset 0x51 through the FL2000 engine, 50 ms after the write.
    usleep(50000);
    {   // NACK check: an address with nothing on it should report an error in the status bits.
        fl_wr(R_I2C_SC, SC_DETECT_BITS | 0x3A | (1u << 7));
        uint32_t st = 0;
        for (int i = 0; i < 100 && !io_err; i++) { usleep(5000); st = fl_rd(R_I2C_SC); if (st & SC_DONE) break; }
        printf("ddc probe: empty address 0x3A: status 0x%08x (done %d, error bits 0x%x)\n", st, !!(st & SC_DONE), (st >> 24) & 0xf);
    }
    for (int k = 0; k < 2 && !io_err; k++) {
        uint32_t v = 0;
        int ok = ddc37_dword(0x51, &v);
        printf("ddc probe: direct 0x37 read %d: %s %02x %02x %02x %02x\n", k, ok ? "failed" : "ok",
               v & 0xff, (v >> 8) & 0xff, (v >> 16) & 0xff, v >> 24);
        usleep(50000);
    }
    // Stale-data check: read the EDID at two offsets, each followed at once by 0x37. A 0x37 result that follows
    // the EDID bytes means the engine is handing back the previous read, not an answer from the monitor.
    for (unsigned off = 0; off <= 8 && !io_err; off += 8) {
        uint32_t a = 0, b = 0;
        int ea = ddc_dword(off, &a), eb = ddc37_dword(0x51, &b);
        printf("ddc probe: stale check: 0x50 off %u %s %08x, then 0x37 %s %08x\n", off,
               ea ? "failed" : "ok", a, eb ? "failed" : "ok", b);
    }
}
static int ddc37_dword(unsigned off, uint32_t *out) {
    fl_wr(R_I2C_SC, SC_DETECT_BITS | 0x37 | (1u << 7) | (off << 8));
    uint32_t st = 0;
    for (int i = 0; i < 100 && !io_err; i++) { usleep(5000); st = fl_rd(R_I2C_SC); if (st & SC_DONE) break; }
    if (io_err || !(st & SC_DONE) || (st & SC_STATUS)) return -1;
    *out = fl_rd(R_I2C_RD);
    return 0;
}
static int ddc_dword(unsigned off, uint32_t *out) {
    fl_wr(R_I2C_SC, SC_DETECT_BITS | 0x50 | (1u << 7) | (off << 8));
    uint32_t st = 0;
    for (int i = 0; i < 100 && !io_err; i++) { usleep(5000); st = fl_rd(R_I2C_SC); if (st & SC_DONE) break; }
    if (io_err || !(st & SC_DONE) || (st & SC_STATUS)) return -1;
    *out = fl_rd(R_I2C_RD);
    return 0;
}
static uint8_t edid_raw[256];
static void read_edid(void) {
    memset(&edid, 0, sizeof edid);
    memset(edid_raw, 0, sizeof edid_raw);
    uint8_t b[256] = {0}; int n = 0;
    for (unsigned off = 0; off < 128 && !io_err; off += 4) {
        uint32_t v; if (ddc_dword(off, &v)) break;
        memcpy(b + off, &v, 4); n = off + 4;
    }
    static const uint8_t hdr[8] = {0, 255, 255, 255, 255, 255, 255, 0};
    unsigned sum = 0; for (int i = 0; i < 128; i++) sum += b[i];
    if (n < 128 || memcmp(b, hdr, 8) || (sum & 255)) { printf("monitor identity (EDID) not available; using a generic one\n"); return; }
    edid.valid = 1;
    if (b[126]) {                                           // first extension block (CEA-861): more video modes
        unsigned x = 128;
        for (; x < 256 && !io_err; x += 4) { uint32_t v; if (ddc_dword(x, &v)) break; memcpy(b + x, &v, 4); }
        unsigned xs = 0; for (int i = 128; i < 256; i++) xs += b[i];
        if (x < 256 || (xs & 255)) memset(b + 128, 0, 128); else n = 256;
    }
    memcpy(edid_raw, b, sizeof edid_raw);
    edid.vendor = (b[8] << 8) | b[9]; edid.product = b[10] | b[11] << 8;
    edid.serial = b[12] | b[13] << 8 | b[14] << 16 | (unsigned)b[15] << 24;
    edid.mm_w = b[21] * 10; edid.mm_h = b[22] * 10;
    unsigned lo[2] = { b[25], b[26] };                      // low 2 bits of each chromaticity value
    for (int k = 0; k < 8; k++) edid.prim[k] = ((b[27 + k] << 2) | ((lo[k / 4] >> (6 - 2 * (k % 4))) & 3)) / 1024.0;
    for (int o = 54; o < 126; o += 18) {
        const uint8_t *d = b + o;
        if (d[0] || d[1]) { if (!edid.pref_w) { edid.pref_w = d[2] | (d[4] >> 4) << 8; edid.pref_h = d[5] | (d[7] >> 4) << 8; } }
        else if (d[3] == 0xfc) { memcpy(edid.name, d + 5, 13); for (int i = 0; i < 13; i++) if (edid.name[i] == '\n') edid.name[i] = 0; }
    }
    printf("monitor: %s (%ux%u native)\n", edid.name[0] ? edid.name : "unnamed", edid.pref_w, edid.pref_h);
    if (getenv("FL_EDIDINFO")) printf("  primaries R %.3f,%.3f G %.3f,%.3f B %.3f,%.3f W %.3f,%.3f\n", edid.prim[0], edid.prim[1], edid.prim[2], edid.prim[3], edid.prim[4], edid.prim[5], edid.prim[6], edid.prim[7]);
    if (verbose || getenv("FL_EDIDINFO")) printf("  EDID vendor 0x%04x product 0x%04x serial 0x%08x size %ux%u mm, %u blocks read\n", edid.vendor, edid.product, edid.serial, edid.mm_w, edid.mm_h, n / 128);
}

static uint8_t it_rd(unsigned reg) { return (i2c_dword(1, reg & ~3u, 0) >> ((reg & 3) * 8)) & 0xff; }
static void it_wr(unsigned reg, uint8_t v) {
    if (verbose) printf("    IT66121[0x%02x] <- 0x%02x\n", reg, v);
    uint32_t d = i2c_dword(1, reg & ~3u, 0);
    int sh = (reg & 3) * 8;
    d = (d & ~(0xffu << sh)) | ((uint32_t)v << sh);
    i2c_dword(0, reg & ~3u, d);
}
static void it_upd(unsigned reg, uint8_t mask, uint8_t val) {
    uint8_t cur = it_rd(reg);
    it_wr(reg, (cur & ~mask) | (val & mask));
}

// ---------------- HDMI mode and audio (experimental, off unless asked) ----------------
// The adapter carries a separate USB audio chip (HZD100) wired to the IT66121's I2S input. Our normal output is DVI (no
// infoframes), so nothing reaches the HDMI cable. This switches the bridge to HDMI signalling and sets up 48 kHz stereo
// I2S with an external 256fs clock, following the open Linux IT66121 driver.
static int audio_on = 0;
void fl_set_audio(int on) { audio_on = on; }
static void it_wr_bank1(unsigned reg, uint8_t v) { it_upd(0x0F, 1, 1); it_wr(reg & 0xff, v); it_upd(0x0F, 1, 0); }
static uint8_t it_rd_bank1(unsigned reg) { it_upd(0x0F, 1, 1); uint8_t v = it_rd(reg & 0xff); it_upd(0x0F, 1, 0); return v; }
static void audio_setup(const char *mode) {
    // AVI infoframe: RGB, 16:9, full-range RGB (our pixels are full range), the mode's CEA code
    unsigned vic = !strcmp(mode, "1080p") ? 16 : !strcmp(mode, "720p") ? 4 : !strcmp(mode, "480p") ? 1 : 0;
    uint8_t avi[5] = { 0x10, (uint8_t)(vic ? 0xa8 : 0x88), 0x08, (uint8_t)vic, 0x00 };
    unsigned sum = 0x82 + 0x02 + 0x0d; for (int i = 0; i < 5; i++) sum += avi[i];
    for (int i = 0; i < 5; i++) it_wr_bank1(0x158 + i, avi[i]);
    it_wr_bank1(0x15D, (uint8_t)(0x100 - (sum & 0xff)));
    it_wr(0xC0, 0x01);                       // HDMI signalling
    it_wr(0xCD, 0x03);                       // send the AVI infoframe every frame

    it_wr(0x04, 0x15);                       // hold the audio blocks in reset while configuring
    it_wr(0x58, 0x15);                       // clock: auto oversampling, external 256fs MCLK, auto input clock
    it_upd(0xE0, 0x10, 0);                   // I2S input, not S/PDIF
    unsigned n = 6144;                       // 48 kHz
    it_wr_bank1(0x133, n & 0xff); it_wr_bank1(0x134, (n >> 8) & 0xff); it_wr_bank1(0x135, (n >> 16) & 0xf);
    it_wr(0xF8, 0xC3); it_wr(0xF8, 0xA5);   // unlock, choose the hardware CTS, lock
    it_upd(0xC5, 0x02, 0);
    it_wr(0xF8, 0xFF);
    it_wr(0xE0, 0x00); it_wr(0xE1, 0x01); it_wr(0xE2, 0xE4); it_wr(0xE3, 0x00); it_wr(0xE4, 0x00); it_wr(0xE5, 0x00);   // 16-bit I2S, 1 source
    it_wr_bank1(0x191, 0x00); it_wr_bank1(0x192, 0x00); it_wr_bank1(0x193, 0x01); it_wr_bank1(0x194, 0x02);   // channel status: stereo
    it_wr_bank1(0x198, 0x02); it_wr_bank1(0x199, (uint8_t)(((~2u) << 4) & 0xf0) | 0x2);                       // 48 kHz, 16-bit
    uint8_t aif[5] = { 0x01, 0, 0, 0, 0 };   // audio infoframe: 2 channels, "refer to stream header"
    sum = 0x84 + 0x01 + 0x0a; for (int i = 0; i < 5; i++) sum += aif[i];
    for (int i = 0; i < 5; i++) it_wr_bank1(0x168 + i, aif[i]);
    it_wr_bank1(0x16D, (uint8_t)(0x100 - (sum & 0xff)));
    it_wr(0xCE, 0x03);
    it_upd(0x04, 0x14, 0);                   // release the audio reset
    it_upd(0xE0, 0x0f, 0x01);                // enable I2S input 0
    it_upd(0xC1, 0x01, 0);                   // not muted
}
// Test aid (FL_AUDIO_SWEEP=1): cycle through input-format variants every 12 s so a listener can say which one sounds clean.
static void *audio_sweep(void *arg) {
    static const struct { const char *what; uint8_t e0, e1, clk; unsigned n; } v[] = {   // sweep 2: input choice and sample rate
        { "reference (I2S pin 0, 48 kHz)", 0x01, 0x01, 0x15, 6144 },
        { "S/PDIF input",                  0x11, 0x01, 0x15, 6144 },
        { "S/PDIF input, I2S off",         0x10, 0x01, 0x15, 6144 },
        { "I2S pin 1",                     0x02, 0x01, 0x15, 6144 },
        { "I2S pin 2",                     0x04, 0x01, 0x15, 6144 },
        { "I2S pin 3",                     0x08, 0x01, 0x15, 6144 },
        { "N for 44.1 kHz",                0x01, 0x01, 0x15, 6272 },
        { "N for 32 kHz",                  0x01, 0x01, 0x15, 4096 },
        { "N for 96 kHz",                  0x01, 0x01, 0x15, 12288 },
    };
    int total = sizeof v / sizeof *v;
    for (int i = 0; i < total; i++) {
        it_upd(0x04, 0x14, 0x14);
        it_wr(0x58, v[i].clk); it_wr(0xE0, v[i].e0 & 0xf0); it_wr(0xE1, v[i].e1);
        it_wr_bank1(0x133, v[i].n & 0xff); it_wr_bank1(0x134, (v[i].n >> 8) & 0xff); it_wr_bank1(0x135, (v[i].n >> 16) & 0xf);
        it_upd(0x04, 0x14, 0); it_upd(0xE0, 0x0f, v[i].e0 & 0x0f);
        time_t t = time(NULL); struct tm tm; localtime_r(&t, &tm);
        printf("audio sweep %d/%d at %02d:%02d:%02d: %s\n", i + 1, total, tm.tm_hour, tm.tm_min, tm.tm_sec, v[i].what); fflush(stdout);
        sleep(12);
    }
    return NULL;
}
static void audio_report(void) {
    uint32_t cts = (it_rd_bank1(0x1A2) << 12) | (it_rd_bank1(0x1A1) << 4) | (it_rd_bank1(0x1A0) >> 4);
    printf("audio: HDMI mode on; measured audio clock count (CTS) %u (%s); status 0x%02x 0x%02x\n", cts, cts ? "audio clock present" : "no audio clock from the audio chip",
           it_rd(0x06), it_rd(0x0E));
    printf("audio: bank0 C0=%02x C1=%02x CD=%02x CE=%02x 04=%02x 58=%02x E0..E5=%02x %02x %02x %02x %02x %02x\n", it_rd(0xC0), it_rd(0xC1), it_rd(0xCD), it_rd(0xCE), it_rd(0x04), it_rd(0x58),
           it_rd(0xE0), it_rd(0xE1), it_rd(0xE2), it_rd(0xE3), it_rd(0xE4), it_rd(0xE5));
    printf("audio: bank1 N=%02x %02x %02x  CTS=%02x %02x %02x  AVI=%02x %02x %02x %02x %02x sum %02x  AIF=%02x sum %02x  A0..A3=%02x %02x %02x %02x\n", it_rd_bank1(0x133), it_rd_bank1(0x134), it_rd_bank1(0x135),
           it_rd_bank1(0x130), it_rd_bank1(0x131), it_rd_bank1(0x132), it_rd_bank1(0x158), it_rd_bank1(0x159), it_rd_bank1(0x15A), it_rd_bank1(0x15B), it_rd_bank1(0x15C), it_rd_bank1(0x15D),
           it_rd_bank1(0x168), it_rd_bank1(0x16D), it_rd_bank1(0x1A0), it_rd_bank1(0x1A1), it_rd_bank1(0x1A2), it_rd_bank1(0x1A3));
    fflush(stdout);
}

// ---------------- clock and timing math (same method as the Linux driver) ----------------
#define XTAL 10000000ull
#define VCO_MIN 62500000ull
#define VCO_MAX 1000000000ull
#define PREC 1000000ull
#define MIN_PIX 25000000ull
#define MAX_PIX 148500000ull
#define PPM_MAX 500

struct pll { unsigned pre, mul, div, fn; };

static uint64_t pll_calc(uint64_t clock_mil, struct pll *p, uint32_t *calc) {
    uint64_t best = (uint64_t)-1;
    for (unsigned pre = 1; pre <= 2; pre++)
        for (unsigned mul = 1; mul <= 128; mul++) {
            uint64_t vco = XTAL / pre * mul;
            if (vco < VCO_MIN || vco > VCO_MAX) continue;
            unsigned bd = 0;
            for (unsigned d = 2; d <= 128; d++) {
                if (d == 3 || d == 5) continue;
                uint64_t out = vco * PREC / d;
                uint64_t err = out > clock_mil ? out - clock_mil : clock_mil - out;
                err /= (clock_mil / PREC);
                if (err < best) { best = err; bd = d; }
            }
            if (!bd) continue;
            p->pre = pre; p->mul = mul; p->div = bd;
            p->fn = vco < 125000000 ? 0 : vco < 250000000 ? 1 : vco < 500000000 ? 2 : 3;
            *calc = vco / bd;
        }
    return best;
}

struct mode { const char *name; unsigned clock_khz, hd, hss, hse, ht, vd, vss, vse, vt; int hpos, vpos; };
static int mode_quiet;
static const struct mode modes[] = {
    {"720p", 74250, 1280, 1390, 1430, 1650, 720, 725, 730, 750, 1, 1},
    {"1080p", 148500, 1920, 2008, 2052, 2200, 1080, 1084, 1089, 1125, 1, 1},
    {"480p", 25175, 640, 656, 752, 800, 480, 490, 492, 525, 0, 0},
    {"800x600", 40000, 800, 840, 968, 1056, 600, 601, 605, 628, 1, 1},      // VESA SVGA 60 Hz: the size used for a USB 2.0 link
    {"1080p30", 74250, 1920, 2008, 2052, 2200, 1080, 1084, 1089, 1125, 1, 1},   // CEA 1080p30: half the pixel clock of 1080p60 (test only)
};

static int mode_calc(struct mode *m, struct pll *p) {
    uint64_t clock_mil = (uint64_t)m->clock_khz * 1000 * PREC;
    for (int a = 0; a <= 20; a++) {
        int d = (a + 1) / 2;
        if (a & 1) d = -d;
        if ((int)m->ht + d < (int)m->hse || m->ht + d > 4095) continue;
        uint32_t calc = 0;
        uint64_t err = pll_calc(clock_mil * (m->ht + d) / m->ht, p, &calc);
        if (calc < MIN_PIX || calc > MAX_PIX) continue;
        if (err < PPM_MAX) {
            if (!mode_quiet) printf("  pixel clock %u Hz, error %llu ppm, htotal %u -> %d\n", calc, (unsigned long long)err, m->ht, (int)m->ht + d);
            m->ht += d;
            m->clock_khz = calc / 1000;
            uint32_t c2 = 0;
            if (pll_calc((uint64_t)m->clock_khz * 1000 * PREC, p, &c2) >= PPM_MAX) return -1;
            return 0;
        }
    }
    return -1;
}

// ---------------- the modes on offer: the built-in ones, then whatever else the monitor's EDID lists ----------------
static unsigned mode_hz(const struct mode *m) { uint64_t t = (uint64_t)m->ht * m->vt; return t ? (unsigned)(((uint64_t)m->clock_khz * 1000 + t / 2) / t) : 0; }
#define MAXMODES 40
static struct mode avail[MAXMODES];
static char avail_name[MAXMODES][16];
static int navail;

static void add_mode(struct mode m) {
    unsigned hz = mode_hz(&m);
    if (navail >= MAXMODES || m.hd < 640 || m.hd > 1920 || m.vd < 480 || m.vd > 1080 || m.hd % 8 || hz < 24 || hz > 75) return;
    if (m.hss < m.hd || m.hse <= m.hss || m.ht < m.hse || m.vss < m.vd || m.vse <= m.vss || m.vt < m.vse) return;
    for (int i = 0; i < navail; i++) if (avail[i].hd == m.hd && avail[i].vd == m.vd && mode_hz(&avail[i]) == hz) return;
    struct mode t = m; struct pll p;
    mode_quiet = 1; int bad = mode_calc(&t, &p); mode_quiet = 0;
    if (bad) return;                                          // no usable pixel clock for it
    if (!m.name) {
        if (hz == 60) snprintf(avail_name[navail], sizeof avail_name[0], "%ux%u", m.hd, m.vd);
        else snprintf(avail_name[navail], sizeof avail_name[0], "%ux%u@%u", m.hd, m.vd, hz);
        m.name = avail_name[navail];
    }
    avail[navail++] = m;
}

// VESA DMT timings for the EDID's "established" and "standard" entries, which only give size and refresh rate.
static const struct mode dmt[] = {
    {0, 31500, 640, 656, 720, 840, 480, 481, 484, 500, 0, 0},           {0, 49500, 800, 816, 896, 1056, 600, 601, 604, 625, 1, 1},
    {0, 65000, 1024, 1048, 1184, 1344, 768, 771, 777, 806, 0, 0},       {0, 78750, 1024, 1040, 1136, 1312, 768, 769, 772, 800, 1, 1},
    {0, 108000, 1152, 1216, 1344, 1600, 864, 865, 868, 900, 1, 1},      {0, 83500, 1280, 1352, 1480, 1680, 800, 803, 809, 831, 0, 1},
    {0, 108000, 1280, 1376, 1488, 1800, 960, 961, 964, 1000, 1, 1},     {0, 108000, 1280, 1328, 1440, 1688, 1024, 1025, 1028, 1066, 1, 1},
    {0, 135000, 1280, 1296, 1440, 1688, 1024, 1025, 1028, 1066, 1, 1},  {0, 106500, 1440, 1520, 1672, 1904, 900, 903, 909, 934, 0, 1},
    {0, 108000, 1600, 1624, 1704, 1800, 900, 901, 904, 1000, 1, 1},     {0, 146250, 1680, 1784, 1960, 2240, 1050, 1053, 1059, 1089, 0, 1},
};
static void add_by_size(unsigned w, unsigned h, unsigned hz) {
    for (unsigned i = 0; i < sizeof dmt / sizeof *dmt; i++)
        if (dmt[i].hd == w && dmt[i].vd == h && mode_hz(&dmt[i]) == hz) add_mode(dmt[i]);
}

// CEA-861 video codes (progressive, up to 1080p).
static const struct { uint8_t vic; struct mode m; } cea[] = {
    {2,  {0, 27000, 720, 736, 798, 858, 480, 489, 495, 525, 0, 0}},        {17, {0, 27000, 720, 732, 796, 864, 576, 581, 586, 625, 0, 0}},
    {19, {0, 74250, 1280, 1720, 1760, 1980, 720, 725, 730, 750, 1, 1}},    {31, {0, 148500, 1920, 2448, 2492, 2640, 1080, 1084, 1089, 1125, 1, 1}},
    {32, {0, 74250, 1920, 2558, 2602, 2750, 1080, 1084, 1089, 1125, 1, 1}}, {33, {0, 74250, 1920, 2448, 2492, 2640, 1080, 1084, 1089, 1125, 1, 1}},
    {34, {0, 74250, 1920, 2008, 2052, 2200, 1080, 1084, 1089, 1125, 1, 1}},
};

static void add_detailed(const uint8_t *d) {                  // an 18-byte detailed timing descriptor
    unsigned clk = (d[0] | d[1] << 8) * 10;
    if (!clk || (d[17] & 0x80)) return;                       // not a timing, or interlaced
    unsigned ha = d[2] | (d[4] & 0xf0) << 4, hbl = d[3] | (d[4] & 0x0f) << 8, va = d[5] | (d[7] & 0xf0) << 4, vbl = d[6] | (d[7] & 0x0f) << 8;
    unsigned hso = d[8] | (d[11] & 0xc0) << 2, hsw = d[9] | (d[11] & 0x30) << 4, vso = (d[10] >> 4) | (d[11] & 0x0c) << 2, vsw = (d[10] & 0x0f) | (d[11] & 0x03) << 4;
    int digital = (d[17] & 0x18) == 0x18;
    add_mode((struct mode){0, clk, ha, ha + hso, ha + hso + hsw, ha + hbl, va, va + vso, va + vso + vsw, va + vbl,
                           digital && (d[17] & 2), digital && (d[17] & 4)});
}

static void build_modes(void) {
    navail = 0;
    for (unsigned i = 0; i < sizeof modes / sizeof *modes; i++)
        if (strcmp(modes[i].name, "800x600") && strcmp(modes[i].name, "1080p30")) add_mode(modes[i]);
    if (!edid.valid) return;
    const uint8_t *b = edid_raw;
    for (int o = 54; o < 126; o += 18) add_detailed(b + o);
    if (b[128] == 0x02 && b[130] >= 4 && b[130] <= 127) {     // CEA extension
        for (int o = 132; o < 128 + b[130]; o += 1 + (b[o] & 31)) {
            if (b[o] >> 5 != 2) continue;                     // video data block
            for (int k = 1; k <= (b[o] & 31) && o + k < 256; k++) {
                unsigned v = b[o + k]; if (v >= 129 && v <= 192) v &= 127;
                for (unsigned c = 0; c < sizeof cea / sizeof *cea; c++) if (cea[c].vic == v) add_mode(cea[c].m);
            }
        }
        for (int o = 128 + b[130]; o + 18 <= 255; o += 18) add_detailed(b + o);
    }
    for (int o = 38; o < 54; o += 2) {                        // standard timings
        if (b[o] <= 1) continue;
        unsigned w = (b[o] + 31) * 8, a = b[o + 1] >> 6, hz = (b[o + 1] & 63) + 60;
        add_by_size(w, a == 0 ? w * 10 / 16 : a == 1 ? w * 3 / 4 : a == 2 ? w * 4 / 5 : w * 9 / 16, hz);
    }
    if (b[35] & 0x04) add_by_size(640, 480, 75);              // established timings
    if (b[35] & 0x01) add_mode(modes[3]);                     // 800x600 at 60
    if (b[36] & 0x40) add_by_size(800, 600, 75);
    if (b[36] & 0x08) add_by_size(1024, 768, 60);
    if (b[36] & 0x02) add_by_size(1024, 768, 75);
    if (b[36] & 0x01) add_by_size(1280, 1024, 75);
}

static void set_pll(const struct pll *p) {
    if (verbose) printf("  PLL prescaler=%u multiplier=%u divisor=%u function=%u\n", p->pre, p->mul, p->div, p->fn);
    fl_wr(R_PLL, (p->pre << 8) | (p->fn << 13) | (p->mul << 16) | p->div);
    fl_upd(R_ACLK, (1u << 26) | (1u << 25), 1u << 26); // force PLL up, no forced connect
}

// ---------------- private virtual display API ----------------
@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(NSUInteger)w height:(NSUInteger)h refreshRate:(double)r;
@end
@interface CGVirtualDisplaySettings : NSObject
@property(nonatomic) unsigned int hiDPI;
@property(nonatomic, retain) NSArray *modes;
@end
@interface CGVirtualDisplayDescriptor : NSObject
@property(nonatomic, retain) NSString *name;
@property(nonatomic) unsigned int maxPixelsWide, maxPixelsHigh;
@property(nonatomic) CGSize sizeInMillimeters;
@property(nonatomic) CGPoint redPrimary, greenPrimary, bluePrimary, whitePoint;
@property(nonatomic) unsigned int productID, vendorID, serialNum;
@property(nonatomic, retain) dispatch_queue_t queue;
@end
@interface CGVirtualDisplay : NSObject
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)d;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)s;
@property(readonly) unsigned int displayID;
@end

// ---------------- frame buffers and USB streaming ----------------
#define EP_OUT 0x01
#define SLOTS 6
#define NBUF 10
static unsigned W, H, frame_bytes, bpp = 2;
static int compressed = 1, comp24 = 0;
// Buffering: 0 = short queue, 1 = deep queue, 2 = adaptive (starts at level 1, deepens on late frames, relaxes when calm).
// "level" 0..2 means 4..6 transfer slots in flight and a capture queue of 3..5. All 6 slots are always allocated.
static volatile uint64_t enc_ns, enc_n, enc_max;           // time spent converting/encoding frames
void fl_encode_stats(double *avg_ms, double *max_ms, unsigned long *frames) {
    uint64_t n = enc_n; if (avg_ms) *avg_ms = n ? enc_ns / 1e6 / n : 0; if (max_ms) *max_ms = enc_max / 1e6; if (frames) *frames = n; enc_ns = enc_n = enc_max = 0;
}
static int nslots = 6, buf_mode = 1, buf_level = 2;
static volatile int active_slots = 6;
static volatile unsigned long late_events;
struct late_rec { float gap_ms; int inflight, active; unsigned kb; unsigned long cap; uint64_t at; unsigned long seq; };
static struct late_rec late_ring[32];
static volatile unsigned long late_n; static unsigned long late_printed, late_last_cap, late_bus, late_host;
static unsigned long adapt_seen; static uint64_t adapt_calm;
static volatile uint64_t settle_until;                     // late frames during start-up warm-up do not count
// Colour tint: f.lux, Night Shift and friends set a gamma table on the display. The capture is taken
// before that is applied, so we read the table's white point and scale the frames ourselves.
static volatile int tint_on = 0;
static int tint_poll = 0;
static const char *cur_mode = "1080p";
static unsigned cur_hz = 60;
static void adapt_buffering(void);
static char req_mode[16] = "";
const char *fl_current_mode(void) { return cur_mode; }
const char *fl_requested_mode(void) { return req_mode; }
static volatile uint8_t tint_r = 255, tint_g = 255, tint_b = 255;
static inline uint8x8_t sc8(uint8x8_t v, uint8x8_t g) { return vrshrn_n_u16(vmull_u8(v, g), 8); }
static inline uint8x16_t sc16(uint8x16_t v, uint8x8_t g) { return vcombine_u8(sc8(vget_low_u8(v), g), sc8(vget_high_u8(v), g)); }
void fl_set_buffering(int mode) { buf_mode = mode; }
static uint8_t *bufs[NBUF];
static unsigned buflen[NBUF];             // bytes to send for each buffer
static volatile unsigned last_size = 0;
static int users[NBUF], latest = 0;
static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
static volatile int running = 0, paused = 0, dev_gone = 0, cap_dead = 0;
static volatile unsigned long frames_done = 0, stream_errors = 0, captured = 0;
static volatile int inflight = 0;
static int stall_events = 0;

#define MAXCH 16
struct slot { struct libusb_transfer *frame[MAXCH], *zlp; int buf; volatile int parked; volatile uint64_t t_sub; int fresh; };
static int nch = 1;                                       // frame chunks per transfer (1 = whole frame in one transfer)
void fl_set_chunks(int n) { nch = n < 1 ? 1 : n > MAXCH ? MAXCH : n; }
static struct slot slots[SLOTS];
static pthread_t events_thread;

static int acquire_latest(void) { pthread_mutex_lock(&mu); int b = latest; users[b]++; pthread_mutex_unlock(&mu); return b; }
static void release_buf(int b) { pthread_mutex_lock(&mu); users[b]--; pthread_mutex_unlock(&mu); }

// The chip reports events on a 1-byte interrupt endpoint (0x83 on interface 2). Read it and log it so each late frame can be matched with what the chip itself says. Optional: no
// interface 2 just means no chip reports.
#define EP_INT 0x83
struct chip_ev { uint64_t at; uint8_t byte; };
static struct chip_ev chip_ring[64];
static uint32_t diag_801c = 0;
static volatile unsigned chip_n = 0, chip_printed = 0;
static unsigned long chip_total = 0;
static struct libusb_transfer *intr_xfer; static uint8_t intr_buf[8]; static volatile int intr_pending = 0, intr_claimed = 0;
static void LIBUSB_CALL intr_cb(struct libusb_transfer *t) {
    intr_pending = 0;
    if (t->status == LIBUSB_TRANSFER_COMPLETED && t->actual_length > 0) {
        chip_ring[chip_n % 64] = (struct chip_ev){ clock_gettime_nsec_np(CLOCK_UPTIME_RAW), intr_buf[0] };
        chip_n++; chip_total++;
    }
    if (running && !dev_gone && (t->status == LIBUSB_TRANSFER_COMPLETED || t->status == LIBUSB_TRANSFER_TIMED_OUT)) {
        if (libusb_submit_transfer(t) == 0) intr_pending = 1;
    }
}
static void chip_events_start(void) {
    intr_claimed = libusb_claim_interface(h, 2) == 0;
    if (!intr_claimed) { printf("chip event reports unavailable (cannot claim interface 2)\n"); fflush(stdout); return; }
    intr_xfer = libusb_alloc_transfer(0);
    libusb_fill_interrupt_transfer(intr_xfer, h, EP_INT, intr_buf, 1, intr_cb, NULL, 0);
    if (libusb_submit_transfer(intr_xfer) == 0) { intr_pending = 1; printf("listening for chip event reports (interface 2, endpoint 0x83)\n"); }
    else printf("chip event reports unavailable (cannot read endpoint 0x83)\n");
    fflush(stdout);
}
static void chip_events_stop(void) {
    if (intr_pending && intr_xfer) { libusb_cancel_transfer(intr_xfer); for (int i = 0; i < 50 && intr_pending; i++) libusb_handle_events_timeout(ctx, &(struct timeval){0, 20000}); }
    if (intr_xfer && !intr_pending) { libusb_free_transfer(intr_xfer); intr_xfer = NULL; }
    if (intr_claimed) { libusb_release_interface(h, 2); intr_claimed = 0; }
}
// Completion trace: when each frame was submitted and finished, so each late frame can be shown with the frames around
// it (a short gap right after means the completion was only reported late; no catch-up means a real stall).
struct trace_rec { uint64_t sub, done; unsigned kb; int inflight; };
static struct trace_rec trace_ring[1024];
static volatile unsigned long comp_seq = 0;
// Latency: from the moment a frame was captured and converted to the moment its transfer finished (first send of each frame
// only; a frame that is resent while the screen is still does not count). Add roughly one frame (16.7 ms) of scan-out.
static uint64_t buf_t[NBUF]; static int buf_sent[NBUF];
static volatile uint64_t lat_sum, lat_n, lat_max;
void fl_latency_stats(double *avg_ms, double *max_ms, unsigned long *n) {
    uint64_t c = lat_n, s = lat_sum, m = lat_max; lat_sum = lat_n = lat_max = 0;
    if (avg_ms) *avg_ms = c ? s / 1e6 / c : 0; if (max_ms) *max_ms = m / 1e6; if (n) *n = c;
}
// What our own events thread saw: each wake-up that delivered completions, how long it waited, and how long submit_pair took.
struct ev_rec { uint64_t enter, ret; int cbs; unsigned submit_us; };
static struct ev_rec ev_ring[256]; static volatile unsigned ev_n;
static volatile int ev_cbs; static volatile uint64_t ev_submit_max; static volatile unsigned long off_thread_cbs;
static int libusb_rt = 0;
static volatile unsigned long jit20;           // completion gaps over 20 ms (late-ish, even if not a flicker)
void fl_jitter_stats(unsigned long *over20) { if (over20) *over20 = jit20; jit20 = 0; }
void fl_set_libusb_rt(int on) { libusb_rt = on; }
static int depth_fixed = 0, chipdiag = 0, starve_test = 0;
void fl_set_depth(int n) { depth_fixed = n < 2 ? 0 : n > 6 ? 6 : n; }
void fl_set_chipdiag(int on) { chipdiag = on; }
void fl_set_starve(int on) { starve_test = on; }
static void note_status(enum libusb_transfer_status s) {
    if (s == LIBUSB_TRANSFER_NO_DEVICE) dev_gone = 1;
    if (s != LIBUSB_TRANSFER_COMPLETED && s != LIBUSB_TRANSFER_CANCELLED) stream_errors++;
}
static void LIBUSB_CALL frame_cb(struct libusb_transfer *t);
static void submit_pair(struct slot *sl) {
    sl->buf = acquire_latest();
    sl->fresh = !buf_sent[sl->buf]; buf_sent[sl->buf] = 1;
    sl->t_sub = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    unsigned len = buflen[sl->buf], off = 0, per = nch > 1 ? (((len / nch) + 1023) & ~1023u) : len;
    int r = 0;
    for (int k = 0; k < nch && off < len && !r; k++) {
        unsigned cl = (k == nch - 1 || off + per >= len) ? len - off : per;
        libusb_fill_bulk_transfer(sl->frame[k], h, EP_OUT, bufs[sl->buf] + off, cl, frame_cb, sl, 10000);
        r = libusb_submit_transfer(sl->frame[k]);
        off += cl;
    }
    if (r) { if (r == LIBUSB_ERROR_NO_DEVICE) dev_gone = 1; stream_errors++; release_buf(sl->buf); return; }
    r = libusb_submit_transfer(sl->zlp);
    if (r) { if (r == LIBUSB_ERROR_NO_DEVICE) dev_gone = 1; stream_errors++; release_buf(sl->buf); return; }
    __sync_fetch_and_add(&inflight, 1);
}
static void LIBUSB_CALL frame_cb(struct libusb_transfer *t) { note_status(t->status); }
static void LIBUSB_CALL zlp_cb(struct libusb_transfer *t) {
    struct slot *sl = t->user_data;
    if (t->status == LIBUSB_TRANSFER_COMPLETED) {
        frames_done++;
        static uint64_t prev; static int trace = -1;
        if (trace < 0) trace = getenv("FL_TRACE") != NULL;
        uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);     // a frame arriving late (60 Hz = 16.7 ms) is a flash
        unsigned long my_seq = comp_seq;
        trace_ring[my_seq % 1024] = (struct trace_rec){ sl->t_sub, now, buflen[sl->buf] / 1024, (int)inflight };
        comp_seq = my_seq + 1; sl->t_sub = 0;
        if (pthread_equal(pthread_self(), events_thread)) ev_cbs++; else off_thread_cbs++;
        if (sl->fresh && buf_t[sl->buf] && now > buf_t[sl->buf]) { uint64_t l = now - buf_t[sl->buf]; lat_sum += l; lat_n++; if (l > lat_max) lat_max = l; }
        if (prev && now - prev > 20000000ull && frames_done > 120 && now > settle_until) jit20++;
        if (prev && now - prev > 25000000ull && frames_done > 120 && now > settle_until) {
            late_ring[late_n % 32] = (struct late_rec){ (now - prev) / 1e6f, (int)inflight, active_slots, buflen[sl->buf] / 1024, captured, now, my_seq };
            late_n++;
            if ((now - prev) / 1e6 > (active_slots - 1) * 16.667) late_events++;      // only a gap the queued frames cannot cover is a real stall
        }
        prev = now;
    }
    else note_status(t->status);
    release_buf(sl->buf);
    __sync_fetch_and_sub(&inflight, 1);
    if (running && !paused && !dev_gone && t->status == LIBUSB_TRANSFER_COMPLETED) {
        if ((int)(sl - slots) < active_slots) {
            uint64_t s0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
            submit_pair(sl);
            uint64_t sd = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - s0; if (sd > ev_submit_max) ev_submit_max = sd;
        }
        else sl->parked = 1;                                        // spare slot: wakes up when the queue is deepened
    }
}
// The chip has no frame buffer: if the next frame is late, the screen flickers. Ask for the same
// kind of real-time scheduling audio threads use, so busy animation does not delay resubmission.
static void make_realtime(void) {
    mach_timebase_info_data_t tb; mach_timebase_info(&tb);
    double ms = 1e6 * tb.denom / tb.numer;
    thread_time_constraint_policy_data_t p = { .period = (uint32_t)(8 * ms), .computation = (uint32_t)(0.5 * ms),
                                               .constraint = (uint32_t)(2 * ms), .preemptible = 1 };
    kern_return_t r = thread_policy_set(pthread_mach_thread_np(pthread_self()), THREAD_TIME_CONSTRAINT_POLICY,
                                        (thread_policy_t)&p, THREAD_TIME_CONSTRAINT_POLICY_COUNT);
    if (r != KERN_SUCCESS) printf("could not get real-time scheduling (%d)\n", r);
}
// libusb has an internal thread that receives the macOS USB completions and hands them to us. Ours is real-time; that one is not.
static void raise_libusb_thread(void) {
    thread_act_array_t th; mach_msg_type_number_t n = 0;
    if (task_threads(mach_task_self(), &th, &n)) return;
    mach_timebase_info_data_t tb; mach_timebase_info(&tb);
    double ms = 1e6 * tb.denom / tb.numer;
    thread_time_constraint_policy_data_t p = { .period = (uint32_t)(8 * ms), .computation = (uint32_t)(0.5 * ms), .constraint = (uint32_t)(2 * ms), .preemptible = 1 };
    int found = 0; char names[400] = "";
    for (mach_msg_type_number_t i = 0; i < n; i++) {
        pthread_t pt = pthread_from_mach_thread_np(th[i]); char nm[64] = "";
        if (pt) pthread_getname_np(pt, nm, sizeof nm);
        if (strlen(names) < 330) { strcat(names, nm[0] ? nm : "-"); strcat(names, ","); }
        if (strstr(nm, "libusb") && libusb_rt && thread_policy_set(th[i], THREAD_TIME_CONSTRAINT_POLICY, (thread_policy_t)&p, THREAD_TIME_CONSTRAINT_POLICY_COUNT) == KERN_SUCCESS) found++;
        mach_port_deallocate(mach_task_self(), th[i]);
    }
    vm_deallocate(mach_task_self(), (vm_address_t)th, n * sizeof *th);
    printf("libusb thread: %s (threads: %s)\n", found ? "raised to real-time" : libusb_rt ? "NOT found" : "left at normal priority", names);
    fflush(stdout);
}
static void *events(void *arg) {
    (void)arg;
    make_realtime();
    while (running || inflight > 0) {
        uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW); ev_cbs = 0; ev_submit_max = 0;
        libusb_handle_events_timeout(ctx, &(struct timeval){0, 100000});
        if (ev_cbs) { ev_ring[ev_n % 256] = (struct ev_rec){ t0, clock_gettime_nsec_np(CLOCK_UPTIME_RAW), ev_cbs, (unsigned)(ev_submit_max / 1000) }; ev_n++; }
    }
    return NULL;
}
static void restart_stream(void) {
    paused = 1;
    for (int i = 0; i < nslots; i++) { for (int k = 0; k < MAXCH; k++) libusb_cancel_transfer(slots[i].frame[k]); libusb_cancel_transfer(slots[i].zlp); }
    for (int i = 0; i < 50 && inflight > 0; i++) usleep(20000);
    // where did each in-flight frame stop? (status 0 = completed, 3 = cancelled; bytes the host controller moved before the cancel)
    printf("  stall state:");
    for (int i = 0; i < active_slots && i < nslots; i++) {
        struct slot *sl = &slots[i];
        unsigned moved = 0, total = 0; int st = 0;
        for (int k = 0; k < nch; k++) { moved += sl->frame[k]->actual_length; total += sl->frame[k]->length; if (sl->frame[k]->status) st = sl->frame[k]->status; }
        printf(" [slot %d: data %u of %u bytes (%d%%), status %d, zlp status %d]", i, moved, total, total ? (int)(100.0 * moved / total) : 0, st, sl->zlp->status);
    }
    printf("\n"); fflush(stdout);
    libusb_clear_halt(h, EP_OUT);
    paused = 0;
    for (int i = 0; i < nslots; i++) { if (i < active_slots) { slots[i].parked = 0; submit_pair(&slots[i]); } else slots[i].parked = 1; }
}

// ---------------- BGRA (macOS) -> wire format: drop alpha, then swap the two dwords of every 8-byte word
static int dither = 1;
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

// ---------------- compressed format: the chip's 16-bit run-length mode (RGB555) ----------------
// The stream is little-endian 16-bit units:
//   bit 15 set   = one literal pixel (low 15 bits)
//   bit 15 clear = repeat the previous pixel this many more times (max 0x7fff)
// then, like the raw formats, the two dwords of every 8-byte word are swapped.
// A run never costs more than the pixels it replaces, so a frame is never larger than raw 16-bit.
// When frames get large, low colour bits are ignored in run matching (slightly lossy).
static const uint16_t match_mask[4] = {0x7fff, 0x7bde, 0x739c, 0x6318};
static int level = 0;
// Dither by row, not by pixel: every pixel on a line gets the same nudge before truncating to
// 5 bits, so band edges are staggered between lines while horizontal runs stay intact.
static int row_dither = 1;
static const uint8_t row_nudge[4] = {0, 4, 2, 6};
static unsigned size_high = 2000000u, size_low = 900000u;   // 16-bit compressed: frame size above/below which the next frames get a coarser/finer level (FL_CAP=<bytes> sets the high mark; the low mark is 0.8x)

static inline unsigned put_run(uint16_t *o, unsigned n, uint16_t px, unsigned len) {
    while (len) {
        o[n++] = px | 0x8000; len--;
        if (len) { unsigned c = len > 0x7fff ? 0x7fff : len; o[n++] = (uint16_t)c; len -= c; }
    }
    return n;
}
// The stream always ends on a literal pixel (count = run - 2, then one more literal).
static inline unsigned put_run_end(uint16_t *o, unsigned n, uint16_t px, unsigned len) {
    if (len < 2) return put_run(o, n, px, len);
    n = put_run(o, n, px, len - 1);
    o[n++] = px | 0x8000;
    return n;
}
static unsigned finish_stream(uint16_t *o, unsigned n) {
    while (n % 4) o[n++] = 0x8080;                     // pad to 8 bytes
    uint64_t *q = (uint64_t *)o;
    for (unsigned i = 0; i < n / 4; i++) q[i] = (q[i] >> 32) | (q[i] << 32);
    return n * 2;
}
static int wait_ticks = 0, tk_waiting = 0, stall_counted = 0;   // FL_WAIT=<seconds>: on a stall, watch the chip this long before restarting the stream
static int lit_only = 0;                  // FL_LITERAL=1: compressed stream with every pixel as a literal (no runs): same bytes as raw, but through the chip's decompressor
static int per_row = 0;                    // FL_ROWS=1: restart the run at every row (runs continue across rows)
static unsigned encode(const uint8_t *src, size_t stride, uint8_t *dst) {
    static uint16_t line[1920 + 8];
    uint16_t *o = (uint16_t *)dst;
    unsigned n = 0, run = 0;
    uint16_t first = 0, prev = 0, mask = match_mask[level];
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
        x = 0;
        if (per_row && run) { n = put_run(o, n, first, run); run = 0; }      // experiment: every row starts a fresh run
        while (x < W) {
            if (run) {
                uint64_t first4 = first * 0x0001000100010001ull;
                while (x + 4 <= W) {                    // fast path through long runs
                    uint64_t four; memcpy(&four, line + x, 8);
                    if (four != first4) break;          // exact only: near matches go through the gravity check below
                    run += 4; x += 4; prev = first;
                }
                if (x >= W) break;
                // gravity: a pixel that matches only under the mask but equals the pixel before it exactly is a new flat colour
                if (!((line[x] ^ first) & mask) && !(line[x] != first && line[x] == prev)) { prev = line[x]; run++; x++; continue; }
                n = put_run(o, n, first, run);
            }
            first = line[x++]; run = 1; prev = first;
        }
    }
    if (run) n = put_run_end(o, n, first, run);
    unsigned size = finish_stream(o, n);
    if (size > size_high && level < 3) level++;
    else if (size < size_low && level > 0) level--;
    return size;
}

// 24-bit variant: 3-byte units. Literal pixel = B, G, (R >> 1) | 0x80 (red keeps 7 bits); repeat count =
// 3-byte little-endian number with the top bit clear (max 0x7fffff).
static inline unsigned put_run24(uint8_t *o, unsigned n, uint32_t px, unsigned len) {
    while (len) {
        o[n++] = px & 0xff; o[n++] = (px >> 8) & 0xff; o[n++] = ((px >> 17) & 0x7f) | 0x80; len--;
        if (len) { unsigned c = len > 0x7fffff ? 0x7fffff : len; o[n++] = c & 0xff; o[n++] = (c >> 8) & 0xff; o[n++] = (c >> 16) & 0x7f; len -= c; }
    }
    return n;
}
static inline unsigned put_run24_end(uint8_t *o, unsigned n, uint32_t px, unsigned len) {
    if (len < 2) return put_run24(o, n, px, len);
    n = put_run24(o, n, px, len - 1);
    return put_run24(o, n, px, 1);
}
static unsigned finish_stream24(uint8_t *o, unsigned n) {
    while (n % 8) o[n++] = 0x80;
    uint64_t *q = (uint64_t *)o;
    for (unsigned i = 0; i < n / 8; i++) q[i] = (q[i] >> 32) | (q[i] << 32);
    return n;
}
// Pixels whose channels differ only in the lowest TOL_BITS bits count as equal, so smooth gradients form
// runs. The run shows its first pixel, so the error is at most (2^TOL_BITS - 1) shades per channel.
static int tol_bits = 2;
static unsigned encode24(const uint8_t *src, size_t stride, uint8_t *dst) {
    static uint32_t line[1920 + 8];
    unsigned n = 0, run = 0;
    uint32_t first = 0, prev = 0;
    uint32_t ch = (0xffu << tol_bits) & 0xff, M = ch | ch << 8 | ch << 16;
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
        if (per_row && run) { n = put_run24(dst, n, first, run); run = 0; }  // experiment: every row starts a fresh run
        if (lit_only) {                                                      // experiment: 1 = only literal units; 2 = every literal followed by a repeat count of 1 (same bytes, all runs)
            if (lit_only == 3) {                                             // 3 = literals, plus one long run (500-1500 px) on 4 rows per frame, at moving positions
                static unsigned frame_no = 0; if (y == 0) frame_no++;
                unsigned i = 0, run_at = W + 1, L = 0;
                if (y % 270 == frame_no % 270) { L = 500 + (frame_no * 37 + y) % 1001; run_at = (frame_no * 61 + y * 7) % (W - L - 1); }
                while (i < W) {
                    uint32_t px = line[i]; dst[n++] = px & 0xff; dst[n++] = (px >> 8) & 0xff; dst[n++] = ((px >> 17) & 0x7f) | 0x80;
                    if (i == run_at) { dst[n++] = L & 0xff; dst[n++] = (L >> 8) & 0xff; dst[n++] = (L >> 16) & 0x7f; i += L + 1; } else i++;
                }
                continue;
            }
            for (unsigned i = 0; i < W; i += (lit_only == 2 ? 2 : 1)) {
                uint32_t px = line[i]; dst[n++] = px & 0xff; dst[n++] = (px >> 8) & 0xff; dst[n++] = ((px >> 17) & 0x7f) | 0x80;
                if (lit_only == 2) { dst[n++] = 1; dst[n++] = 0; dst[n++] = 0; }
            }
            continue;
        }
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
    }
    if (run) n = put_run24_end(dst, n, first, run);
    return finish_stream24(dst, n);
}

// ---------------- GPU conversion for the raw formats (Metal) ----------------
// Reads the captured IOSurface as a texture (no copy) and writes the wire format straight into the buffer USB sends from.
static NSString *gpu_src = @
"#include <metal_stdlib>\n using namespace metal;\n"
"struct P { uint w, h; uint3 tint; uint mask; };\n"
"constant uchar bm[16]={0,8,2,10,12,4,14,6,3,11,1,9,15,7,13,5};\n"
"inline uint3 px(texture2d<float,access::read> t, uint2 p, constant P& c){ float4 f=t.read(p); uint3 v=uint3(rint(f.xyz*255.0)); /* r,g,b */\n"
"  return (v*c.tint+128)>>8; }\n"
// 24-bit: one thread = 8 pixels = 24 bytes = 3 qwords; write swapped dwords
"kernel void raw24(texture2d<float,access::read> t[[texture(0)]], device uint* o[[buffer(0)]], constant P& c[[buffer(1)]], uint gid[[thread_position_in_grid]]){\n"
"  uint p0=gid*8; if(p0>=c.w*c.h) return; uint y=p0/c.w, x=p0%c.w; uchar b[24];\n"
"  for(uint i=0;i<8;i++){ uint3 v=px(t,uint2(x+i,y),c); b[i*3]=v.z; b[i*3+1]=v.y; b[i*3+2]=v.x; }\n"
"  uint d[6]; for(uint k=0;k<6;k++) d[k]=b[k*4]|(b[k*4+1]<<8)|(b[k*4+2]<<16)|(uint(b[k*4+3])<<24);\n"
"  uint base=gid*6; o[base]=d[1];o[base+1]=d[0];o[base+2]=d[3];o[base+3]=d[2];o[base+4]=d[5];o[base+5]=d[4]; }\n"
// 565 dithered: one thread = 4 pixels = 1 qword
"kernel void raw565(texture2d<float,access::read> t[[texture(0)]], device ushort* o[[buffer(0)]], constant P& c[[buffer(1)]], uint gid[[thread_position_in_grid]]){\n"
"  uint p0=gid*4; if(p0>=c.w*c.h) return; uint y=p0/c.w, x=p0%c.w; ushort u[4];\n"
"  for(uint i=0;i<4;i++){ uint3 v=px(t,uint2(x+i,y),c); uint n=bm[(y&3)*4+((x+i)&3)]; uint r=min(v.x+n/2,255u), g=min(v.y+n/4,255u), bb=min(v.z+n/2,255u);\n"
"    u[i]=((r&0xf8)<<8)|((g&0xfc)<<3)|(bb>>3); }\n"
"  uint base=gid*4; o[base]=u[2];o[base+1]=u[3];o[base+2]=u[0];o[base+3]=u[1]; }\n";
static int gpu_wanted = 0, gpu_on = 0, gpu_check = 0, gpu_checked = 0, gpu_bad = 0;
void fl_set_gpu(int on) { gpu_wanted = on; }
static id<MTLDevice> gdev; static id<MTLCommandQueue> gq; static id<MTLComputePipelineState> gp24, gp565;
static CVMetalTextureCacheRef gtc; static id<MTLBuffer> gbuf[NBUF];
static uint8_t *gpu_scratch;
static void gpu_teardown(void) {
    for (int i = 0; i < NBUF; i++) gbuf[i] = nil;
    if (gtc) { CFRelease(gtc); gtc = NULL; }
    gq = nil; gp24 = gp565 = nil; gdev = nil;
    free(gpu_scratch); gpu_scratch = NULL; gpu_on = 0;
}
static int gpu_setup(void) {
    gdev = MTLCreateSystemDefaultDevice(); if (!gdev) return 0;
    NSError *e = nil;
    id<MTLLibrary> lib = [gdev newLibraryWithSource:gpu_src options:nil error:&e];
    if (!lib) { printf("GPU: shader build failed: %s\n", e.localizedDescription.UTF8String); return 0; }
    gp24 = [gdev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"raw24"] error:&e];
    gp565 = [gdev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"raw565"] error:&e];
    gq = [gdev newCommandQueue];
    if (!gp24 || !gp565 || !gq || CVMetalTextureCacheCreate(NULL, NULL, gdev, NULL, &gtc)) return 0;
    size_t len = ((size_t)W * H * 3 + 16 + 16383) & ~(size_t)16383;
    for (int i = 0; i < NBUF; i++) {
        gbuf[i] = [gdev newBufferWithBytesNoCopy:bufs[i] length:len options:MTLResourceStorageModeShared deallocator:nil];
        if (!gbuf[i]) return 0;
    }
    if (gpu_check) gpu_scratch = malloc((size_t)W * H * 3 + 16);
    return 1;
}
static int gpu_convert(CVPixelBufferRef pb, int idx) {
    @autoreleasepool {
        CVMetalTextureRef ct = NULL;
        if (CVMetalTextureCacheCreateTextureFromImage(NULL, gtc, pb, NULL, MTLPixelFormatBGRA8Unorm, W, H, 0, &ct) || !ct) return 0;
        id<MTLTexture> tx = CVMetalTextureGetTexture(ct);
        struct { uint32_t w, h, pad0, pad1; uint32_t t[4]; uint32_t mask, pad2[3]; } P = { W, H, 0, 0, { tint_on ? tint_r : 256u, tint_on ? tint_g : 256u, tint_on ? tint_b : 256u, 0 }, 0, {0, 0, 0} };
        id<MTLCommandBuffer> cb = [gq commandBuffer];
        id<MTLComputeCommandEncoder> en = [cb computeCommandEncoder];
        [en setTexture:tx atIndex:0]; [en setBuffer:gbuf[idx] offset:0 atIndex:0]; [en setBytes:&P length:sizeof P atIndex:1];
        [en setComputePipelineState:bpp == 3 ? gp24 : gp565];
        [en dispatchThreads:MTLSizeMake((size_t)W * H / (bpp == 3 ? 8 : 4), 1, 1) threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
        [en endEncoding]; [cb commit]; [cb waitUntilCompleted];
        int ok = cb.error == nil;
        CFRelease(ct);
        return ok;
    }
}

@interface Cap : NSObject <SCStreamOutput, SCStreamDelegate>
@end
@implementation Cap
- (void)stream:(SCStream *)st didOutputSampleBuffer:(CMSampleBufferRef)sb ofType:(SCStreamOutputType)t {
    if (t != SCStreamOutputTypeScreen || !running) return;
    CFArrayRef atts = CMSampleBufferGetSampleAttachmentsArray(sb, false);
    if (atts && CFArrayGetCount(atts)) {
        NSNumber *stn = ((__bridge NSDictionary *)CFArrayGetValueAtIndex(atts, 0))[SCStreamFrameInfoStatus];
        if (stn && stn.longValue != SCFrameStatusComplete) return;
    }
    CVImageBufferRef pb = CMSampleBufferGetImageBuffer(sb);
    if (!pb) return;
    captured++;
    if (CVPixelBufferGetWidth(pb) != W || CVPixelBufferGetHeight(pb) != H) return;
    int idx = -1;
    pthread_mutex_lock(&mu);
    for (int i = 0; i < NBUF; i++) if (i != latest && users[i] == 0) { idx = i; break; }
    pthread_mutex_unlock(&mu);
    if (idx < 0) return;
    if (gpu_on && !compressed) {
        uint64_t g0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        if (gpu_convert(pb, idx)) {
            buflen[idx] = frame_bytes; last_size = frame_bytes;
            uint64_t dt = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - g0; enc_ns += dt; enc_n++; if (dt > enc_max) enc_max = dt;
            if (gpu_check && gpu_checked < 30 && gpu_scratch) {            // debug: compare with the CPU path byte for byte
                CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
                convert(CVPixelBufferGetBaseAddress(pb), CVPixelBufferGetBytesPerRow(pb), gpu_scratch);
                CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
                if (memcmp(gpu_scratch, bufs[idx], frame_bytes)) gpu_bad++;
                if (++gpu_checked == 30) { printf("GPU check: %d of 30 frames differ from the CPU conversion\n", gpu_bad); fflush(stdout); }
            }
            buf_t[idx] = clock_gettime_nsec_np(CLOCK_UPTIME_RAW); buf_sent[idx] = 0;
            pthread_mutex_lock(&mu); latest = idx; pthread_mutex_unlock(&mu);
            return;
        }
        static int warned; if (!warned++) { printf("GPU conversion failed; using the CPU\n"); fflush(stdout); }
    }
    CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
    uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    if (comp24) buflen[idx] = encode24(CVPixelBufferGetBaseAddress(pb), CVPixelBufferGetBytesPerRow(pb), bufs[idx]);
    else if (compressed) buflen[idx] = encode(CVPixelBufferGetBaseAddress(pb), CVPixelBufferGetBytesPerRow(pb), bufs[idx]);
    else { convert(CVPixelBufferGetBaseAddress(pb), CVPixelBufferGetBytesPerRow(pb), bufs[idx]); buflen[idx] = frame_bytes; }
    last_size = buflen[idx];
    { uint64_t dt = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0; enc_ns += dt; enc_n++; if (dt > enc_max) enc_max = dt; }
    CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
    buf_t[idx] = clock_gettime_nsec_np(CLOCK_UPTIME_RAW); buf_sent[idx] = 0;
    pthread_mutex_lock(&mu); latest = idx; pthread_mutex_unlock(&mu);
}
- (void)stream:(SCStream *)st didStopWithError:(NSError *)e {
    printf("capture stopped: %s\n", e.localizedDescription.UTF8String); fflush(stdout);
    cap_dead = 1;
}
@end

// ---------------- session state ----------------
static CGVirtualDisplay *vdisplay;
static SCStreamConfiguration *scfg;
static SCStream *stream;
static Cap *cap;
static int st_ctx, st_h, st_claimed, st_thread, st_slots, st_stream;

static void on_main(void (^blk)(void)) {
    if ([NSThread isMainThread]) blk(); else dispatch_sync(dispatch_get_main_queue(), blk);
}
static int wait_sem(dispatch_semaphore_t s, double secs) {
    return dispatch_semaphore_wait(s, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(secs * NSEC_PER_SEC)));
}

void fl_set_verbose(int v) { verbose = v; }

static int link_speed = 0;
int fl_present(void) {
    static libusb_context *scan;
    if (!scan && libusb_init(&scan)) return 0;
    libusb_device **list;
    ssize_t n = libusb_get_device_list(scan, &list);
    int found = 0;
    for (ssize_t i = 0; i < n; i++) {
        struct libusb_device_descriptor d;
        if (!libusb_get_device_descriptor(list[i], &d) && d.idVendor == 0x1d5c && d.idProduct == 0x2000) { found = 1; link_speed = libusb_get_device_speed(list[i]); }
    }
    if (n >= 0) libusb_free_device_list(list, 1);
    return found;
}

void fl_stop(void) {
    if (st_stream) {
        dispatch_semaphore_t s = dispatch_semaphore_create(0);
        [stream stopCaptureWithCompletionHandler:^(NSError *e) { dispatch_semaphore_signal(s); }];
        wait_sem(s, 3);
        stream = nil; cap = nil; st_stream = 0;
    }
    running = 0;
    if (st_slots) {
        paused = 1;
        for (int i = 0; i < nslots; i++) { for (int k = 0; k < MAXCH; k++) libusb_cancel_transfer(slots[i].frame[k]); libusb_cancel_transfer(slots[i].zlp); }
        for (int i = 0; i < 100 && inflight > 0; i++) usleep(10000);
    }
    if (st_thread) { pthread_join(events_thread, NULL); st_thread = 0; }
    if (st_slots) {
        if (inflight <= 0) for (int i = 0; i < nslots; i++) { for (int k = 0; k < MAXCH; k++) libusb_free_transfer(slots[i].frame[k]); libusb_free_transfer(slots[i].zlp); }
        st_slots = 0;
    }
    if (off_thread_cbs) printf("completions handled outside our events thread: %lu\n", off_thread_cbs);
    chip_events_stop();
    if (st_h && !dev_gone) { io_err = 0; fl_upd(R_RST, 1u << 15, 1u << 15); }   // blank the output
    if (st_claimed) { libusb_release_interface(h, 0); st_claimed = 0; }
    if (st_h) { libusb_close(h); h = NULL; st_h = 0; }
    if (st_ctx) { libusb_exit(ctx); ctx = NULL; st_ctx = 0; }
    gpu_teardown();
    for (int i = 0; i < NBUF; i++) { free(bufs[i]); bufs[i] = NULL; }
    if (vdisplay) on_main(^{ vdisplay = nil; });
    paused = 0;
}

#define FAIL(...) do { snprintf(err, errlen, __VA_ARGS__); fl_stop(); return -1; } while (0)

unsigned fl_frame_size(void) { return last_size; }

int fl_start(const char *want, enum fl_format format, char *err, size_t errlen) {
    if (!strcmp(want, "auto")) want = "1080p";

    if (format == FL_AUTO) {
        fl_present();                                       // reads the link speed
        format = link_speed >= LIBUSB_SPEED_SUPER ? FL_RGB888 : FL_COMPRESSED;
        printf("link speed %s: using %s\n", link_speed >= LIBUSB_SPEED_SUPER ? "USB 3" : "USB 2 or unknown", format == FL_RGB888 ? "24-bit raw" : "compressed");
    }
    io_err = 0; dev_gone = 0; cap_dead = 0; running = 0; paused = 0; inflight = 0;
    frames_done = stream_errors = captured = 0; stall_events = 0; latest = 0; tint_poll = 0;
    memset(users, 0, sizeof users);
    comp24 = format == FL_COMPRESSED24;
    compressed = format == FL_COMPRESSED || comp24;
    nslots = SLOTS; buf_level = buf_mode == 2 ? 1 : buf_mode ? 2 : 0; active_slots = depth_fixed ? depth_fixed : 4 + buf_level; late_events = 0; settle_until = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + 20000000000ull; tint_on = 0;
    if (getenv("FL_TOL")) tol_bits = atoi(getenv("FL_TOL"));
    wait_ticks = getenv("FL_WAIT") ? atoi(getenv("FL_WAIT")) * 4 : 0;
    if (getenv("FL_CAP")) { size_high = (unsigned)atoi(getenv("FL_CAP")); size_low = size_high / 5 * 4; printf("16-bit compressed size cap: %u bytes\n", size_high); }
    lit_only = getenv("FL_LITERAL") ? atoi(getenv("FL_LITERAL")) : 0;
    if (lit_only && compressed) printf("compressed stream: literal units only (no runs)\n");
    per_row = getenv("FL_ROWS") != NULL && atoi(getenv("FL_ROWS")) > 0;
    if (per_row && compressed) printf("compressed stream: every row starts a fresh run\n");
    if (depth_fixed) printf("fixed queue depth: %d frames in flight\n", depth_fixed);
    bpp = format == FL_RGB888 ? 3 : 2; dither = format == FL_RGB565_DITHER; init_dither();
    level = 0;
    row_dither = getenv("FL_DITHER") != NULL;      // off by default: it doubled stalls in testing
    struct pll nominal; uint32_t c0 = 0;
    if (pll_calc(MIN_PIX * PREC, &nominal, &c0) >= PPM_MAX) FAIL("clock calculation failed");

    if (libusb_init(&ctx)) FAIL("libusb init failed");
    st_ctx = 1;
    h = libusb_open_device_with_vid_pid(ctx, 0x1d5c, 0x2000);
    if (!h) FAIL("adapter not found (plugged in?)");
    st_h = 1;
    if (libusb_claim_interface(h, 0) || libusb_set_interface_alt_setting(h, 0, 1)) FAIL("cannot claim the adapter (another copy running?)");
    st_claimed = 1;
    chip_n = chip_printed = 0; chip_total = 0;
    hide_drive();

    fl_upd(R_RST, 1u << 15, 1u << 15); usleep(10000);
    set_pll(&nominal);
    fl_upd(R_I2C_SC, SC_DETECT_BITS, 0);
    fl_upd(R_I2C_SC, SC_DETECT_BITS, 1u << 30);
    usleep(750000);
    fl_upd(R_I2C_SC, SC_DETECT_BITS, SC_DETECT_BITS);
    fl_upd(R_CTRL3, 1u << 10, 0);
    fl_upd(R_USB_LPM, (1u << 19) | (1u << 20), (1u << 19) | (1u << 20));
    fl_upd(R_USB_CTRL, 1u << 17, 0);
    uint32_t id = i2c_dword(1, 0, 0);
    if (io_err) FAIL("USB register access failed");
    if ((id & 0xffff) != 0x4954 || ((id >> 16) & 0xff) != 0x12) FAIL("the HDMI bridge is not an IT66121 (unsupported adapter)");
    read_edid();
    if (getenv("FL_DDC_PROBE")) { ddc_probe(); FAIL("DDC probe finished; nothing was streamed"); }
    if (getenv("FL_DDC_CMP")) { cmp_ddc(); FAIL("DDC compare finished; nothing was streamed"); }
    if (getenv("FL_DDC_SOFT")) { soft_ddc(); FAIL("DDC soft test finished; nothing was streamed"); }
    build_modes();
    if (getenv("FL_LISTMODES")) {
        for (int i = 0; i < navail; i++) printf("mode %-14s %ux%u @ %u Hz, %u kHz\n", avail[i].name, avail[i].hd, avail[i].vd, mode_hz(&avail[i]), avail[i].clock_khz);
        FAIL("mode list printed; nothing was streamed");
    }
    struct mode m = {0};
    for (unsigned i = 0; i < sizeof modes / sizeof *modes; i++) if (!strcmp(modes[i].name, want)) m = modes[i];
    for (int i = 0; i < navail && !m.name; i++) if (!strcmp(avail[i].name, want)) m = avail[i];
    if (!m.name) {                                            // a saved choice this monitor does not list
        printf("mode %s is not available on this monitor; using 1080p\n", want);
        for (unsigned i = 0; i < sizeof modes / sizeof *modes; i++) if (!strcmp(modes[i].name, "1080p")) m = modes[i];
    }
    cur_mode = m.name; cur_hz = mode_hz(&m);
    W = m.hd; H = m.vd; frame_bytes = ((W * H * bpp) + 7) & ~7u;

    struct pll modepll;
    if (mode_calc(&m, &modepll)) FAIL("cannot reach the %s pixel clock", want);
    for (int i = 0; i < NBUF; i++) {                      // start with black frames
        { size_t bl = ((size_t)W * H * 3 + 16 + 16383) & ~(size_t)16383; if (posix_memalign((void **)&bufs[i], 16384, bl)) FAIL("out of memory"); memset(bufs[i], 0, bl); }
        buflen[i] = comp24 ? finish_stream24(bufs[i], put_run24_end(bufs[i], 0, 0, W * H))
                  : compressed ? finish_stream((uint16_t *)bufs[i], put_run_end((uint16_t *)bufs[i], 0, 0, W * H)) : frame_bytes;
    }
    last_size = buflen[0];
    gpu_check = getenv("FL_GPU_CHECK") != NULL;
    gpu_on = gpu_wanted && !compressed && (bpp == 3 || (bpp == 2 && dither));
    if (gpu_on) {
        if (gpu_setup()) printf("GPU conversion on (%s)\n", bpp == 3 ? "24-bit" : "16-bit dithered");
        else { gpu_teardown(); printf("GPU setup failed; using the CPU\n"); }
        fflush(stdout);
    }
    gpu_checked = gpu_bad = 0;

    if (getenv("FL_EDID_SERIAL"))edid.serial = (unsigned)strtoul(getenv("FL_EDID_SERIAL"), NULL, 0);
    if (getenv("FL_EDID_NOSIZE")) edid.mm_w = edid.mm_h = 0;
    if (getenv("FL_EDID_VENDOR")) edid.vendor = (unsigned)strtoul(getenv("FL_EDID_VENDOR"), NULL, 0);
    if (getenv("FL_EDID_NONAME")) edid.name[0] = 0;
    if (getenv("FL_EDID_PRODUCT")) edid.product = (unsigned)strtoul(getenv("FL_EDID_PRODUCT"), NULL, 0);
    if (getenv("FL_NOEDID")) { edid.valid = 0; printf("FL_NOEDID: using a generic monitor identity\n"); }
    set_pll(&modepll);
    fl_wr(R_HS1, (m.hd << 16) | m.ht);
    fl_wr(R_HS2, ((m.hse - m.hss) << 16) | (m.ht - m.hss + 1));
    fl_wr(R_VS1, (m.vd << 16) | m.vt);
    unsigned vstart = m.vt - m.vss + 1;
    fl_wr(R_VS2, ((m.vse - m.vss) << 16) | vstart | ((vstart < 1023 ? vstart : 1023) << 20));
    fl_upd(R_PXCLK, (1u << 2) | (1u << 3), (m.hpos << 2) | (m.vpos << 3));
    fl_upd(R_PXCLK, (1u << 13) | (1u << 1) | (1u << 6) | (1u << 25) | (1u << 31) | (1u << 24) | (1u << 26) | (1u << 27) | (1u << 0), 0);
    fl_upd(R_PXCLK, 1u << 0, 1u << 0);
    fl_upd(R_PXCLK, 1u << 6, 0);
    if (compressed) {
        if (!comp24) fl_upd(R_PXCLK, 1u << 31, 1u << 31);   // RGB555 wire format (24-bit mode: no format bit)
        fl_upd(R_PXCLK, 1u << 24, 1u << 24);            // hardware decompression
    } else if (bpp == 2) fl_upd(R_PXCLK, 1u << 6, 1u << 6);   // RGB565 wire format
    fl_upd(R_PXCLK, 1u << 7, 1u << 7);
    if (getenv("FL_PX_SET")) { uint32_t b = (uint32_t)strtoul(getenv("FL_PX_SET"), NULL, 16); fl_upd(R_PXCLK, b, b); printf("experiment: extra bits 0x%08x set in the pixel clock register -> 0x%08x\n", b, fl_rd(R_PXCLK)); }
    fl_upd(R_ACLK, (1u << 29) | (1u << 27) | (1u << 28) | (1u << 24), (1u << 28) | (1u << 24));
    fl_upd(0x801C, 0x3FFF0000, 0);
    fl_upd(R_USB_LPM, 1u << 13, 1u << 13);
    if (io_err) FAIL("USB register access failed");

    libusb_clear_halt(h, EP_OUT);
    for (int i = 0; i < nslots; i++) {
        for (int k = 0; k < MAXCH; k++) slots[i].frame[k] = libusb_alloc_transfer(0);
        slots[i].zlp = libusb_alloc_transfer(0);
        libusb_fill_bulk_transfer(slots[i].zlp, h, EP_OUT, (unsigned char *)"", 0, zlp_cb, &slots[i], 10000);
    }
    st_slots = 1;
    running = 1;
    chip_events_start();
    raise_libusb_thread();
    if (chipdiag && intr_claimed) { diag_801c = fl_rd(0x801C); printf("chip status 0x8000 = 0x%08x, 0x801C = 0x%08x (at start)\n", fl_rd(0x8000), diag_801c); fflush(stdout); }
    if (pthread_create(&events_thread, NULL, events, NULL)) FAIL("cannot start the USB thread");
    st_thread = 1;
    for (int i = 0; i < nslots; i++) {
        slots[i].parked = i >= active_slots;
        if (slots[i].parked) continue;
        submit_pair(&slots[i]);
    }
    usleep(300000);

    int high = m.clock_khz > 80000;
    it_wr(0xCD, 0x00); it_wr(0xC0, 0x00);
    it_upd(0x0F, 1u << 4, 1u << 4);
    it_wr(0x70, 0x01); it_wr(0x72, 0x00); it_wr(0x61, 0x10);
    it_upd(0x62, 0x80 | 0x10, high ? 0x80 : 0x10);
    it_upd(0x64, 0x80 | 0x08, high ? 0x80 : 0x08);
    it_upd(0x64, 0x01, high ? 0 : 0x01);
    it_upd(0x68, 0x10, high ? 0 : 0x10);
    it_upd(0x04, 0x20 | 0x08, 0);
    it_wr(0x61, 0x00);
    it_upd(0x0F, 1u << 4, 0);
    it_upd(0xC1, 0x01, 0);
    it_wr(0xC6, 0x03);
    if (audio_on) { audio_setup(m.name); usleep(1500000); audio_report(); if (getenv("FL_AUDIO_SWEEP")) { pthread_t th; pthread_create(&th, NULL, audio_sweep, NULL); pthread_detach(th); } }
    if (io_err) FAIL("USB register access failed (bridge setup)");
    printf("adapter up: %ux%u (%s)\n", W, H, comp24 ? "compressed 24-bit" : compressed ? "compressed" : bpp == 2 ? (dither ? "RGB565, dithered" : "RGB565") : "RGB888");

    // virtual display + capture
    static unsigned bad_ident[3]; static int bad_ident_set = 0;     // a monitor identity macOS refused to offer for capture (some TVs)
    int generic_ident = bad_ident_set && bad_ident[0] == edid.vendor && bad_ident[1] == edid.product && bad_ident[2] == edid.serial;
retry_virtual_display:;
    __block CGVirtualDisplay *vd = nil;
    __block BOOL vok = NO;
    unsigned vw = W, vh = H;
    on_main(^{
        CGVirtualDisplayDescriptor *d = [[CGVirtualDisplayDescriptor alloc] init];
        d.name = edid.valid && edid.name[0] ? [NSString stringWithUTF8String:edid.name] : @"USB display (FL2000)";
        d.maxPixelsWide = 1920; d.maxPixelsHigh = 1080;
        d.sizeInMillimeters = edid.mm_w ? CGSizeMake(edid.mm_w, edid.mm_h) : CGSizeMake(509, 286);
        BOOL real_ident = edid.valid && !generic_ident;       // the monitor's own vendor/product/serial (colour profiles key on them)
        d.vendorID = real_ident ? edid.vendor : 0x1d5c; d.productID = real_ident ? edid.product : 0x2000; d.serialNum = real_ident ? edid.serial : 1;
        if (edid.valid && !getenv("FL_EDID_NOPRIM") && [d respondsToSelector:@selector(setRedPrimary:)]) {
            d.redPrimary = CGPointMake(edid.prim[0], edid.prim[1]); d.greenPrimary = CGPointMake(edid.prim[2], edid.prim[3]);
            d.bluePrimary = CGPointMake(edid.prim[4], edid.prim[5]); d.whitePoint = CGPointMake(edid.prim[6], edid.prim[7]);
        }
        d.queue = dispatch_get_main_queue();
        if (getenv("FL_EDIDINFO")) printf("virtual display identity: '%s' vendor 0x%x product 0x%x serial 0x%x size %.0fx%.0f mm primaries %s\n", d.name.UTF8String, d.vendorID, d.productID, d.serialNum, d.sizeInMillimeters.width, d.sizeInMillimeters.height, (edid.valid && !getenv("FL_EDID_NOPRIM")) ? "yes" : "default");
        vd = [[CGVirtualDisplay alloc] initWithDescriptor:d];
        CGVirtualDisplaySettings *vs = [[CGVirtualDisplaySettings alloc] init];
        vs.hiDPI = 0;
        NSMutableArray *ml = [NSMutableArray arrayWithObject:[[CGVirtualDisplayMode alloc] initWithWidth:vw height:vh refreshRate:cur_hz]];
        for (int k = 0; k < navail; k++)                                      // the others, chosen in macOS Displays settings
            if (avail[k].hd != vw || avail[k].vd != vh || mode_hz(&avail[k]) != cur_hz) [ml addObject:[[CGVirtualDisplayMode alloc] initWithWidth:avail[k].hd height:avail[k].vd refreshRate:mode_hz(&avail[k])]];
        vs.modes = ml;
        vok = vd && [vd applySettings:vs];
        vdisplay = vd;
    });
    if (!vok) FAIL("could not create the virtual display (the private API may have changed)");
    usleep(2000000);

    // macOS remembers the last resolution used on "this monitor" and offers scaled modes, so a
    // 1080p session could silently come up at 720p and be stretched. Force the matching mode.
    on_main(^{
        NSDictionary *opt = @{(__bridge NSString *)kCGDisplayShowDuplicateLowResolutionModes: @YES};
        NSArray *all = CFBridgingRelease(CGDisplayCopyAllDisplayModes(vd.displayID, (__bridge CFDictionaryRef)opt));
        for (NSObject *o in all) {
            CGDisplayModeRef dm = (__bridge CGDisplayModeRef)o;
            if (CGDisplayModeGetWidth(dm) == vw && CGDisplayModeGetHeight(dm) == vh &&
                CGDisplayModeGetPixelWidth(dm) == vw && CGDisplayModeGetPixelHeight(dm) == vh && fabs(CGDisplayModeGetRefreshRate(dm) - cur_hz) < 1) {
                CGError ce = CGDisplaySetDisplayMode(vd.displayID, dm, NULL);
                if (ce) printf("could not set %ux%u on the virtual display (error %d)\n", vw, vh, ce);
                break;
            }
        }
    });
    usleep(500000);

    __block SCDisplay *target = nil; __block NSError *serr = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    unsigned vid = vd.displayID;
    [SCShareableContent getShareableContentWithCompletionHandler:^(SCShareableContent *c, NSError *e) {
        serr = e;
        for (SCDisplay *dd in c.displays) if (dd.displayID == vid) target = dd;
        dispatch_semaphore_signal(sem);
    }];
    if (wait_sem(sem, 10)) FAIL("timed out asking macOS for the displays (Screen Recording permission?)");
    if (!serr && !target && edid.valid && !generic_ident) {
        printf("macOS did not offer the virtual display under this monitor's own vendor/product/serial; retrying with a generic one\n"); fflush(stdout);
        bad_ident[0] = edid.vendor; bad_ident[1] = edid.product; bad_ident[2] = edid.serial; bad_ident_set = 1; generic_ident = 1;
        on_main(^{ vdisplay = nil; vd = nil; });
        usleep(1500000);
        goto retry_virtual_display;
    }
    if (serr || !target) FAIL("cannot capture the virtual display: %s. Allow Screen Recording in System Settings > Privacy & Security",
                              serr ? serr.localizedDescription.UTF8String : "not offered");
    SCContentFilter *f = [[SCContentFilter alloc] initWithDisplay:target excludingWindows:@[]];
    SCStreamConfiguration *cfg = [[SCStreamConfiguration alloc] init];
    cfg.width = W; cfg.height = H; cfg.pixelFormat = kCVPixelFormatType_32BGRA; cfg.colorSpaceName = kCGColorSpaceSRGB;
    cfg.minimumFrameInterval = CMTimeMake(1, 60); cfg.queueDepth = 3 + buf_level; cfg.showsCursor = YES; scfg = cfg;
    cap = [[Cap alloc] init];
    stream = [[SCStream alloc] initWithFilter:f configuration:cfg delegate:cap];
    NSError *e2 = nil;
    // Must be a SERIAL queue: on a concurrent one, two frames arriving together during animation
    // could be written into the same buffer while it is being sent.
    static dispatch_queue_t capq;
    if (!capq) capq = dispatch_queue_create("fl2000.capture", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
    [stream addStreamOutput:cap type:SCStreamOutputTypeScreen sampleHandlerQueue:capq error:&e2];
    if (e2) FAIL("capture setup failed: %s", e2.localizedDescription.UTF8String);
    __block NSError *se = nil; dispatch_semaphore_t s2 = dispatch_semaphore_create(0);
    [stream startCaptureWithCompletionHandler:^(NSError *e) { se = e; dispatch_semaphore_signal(s2); }];
    if (wait_sem(s2, 10)) FAIL("capture did not start");
    if (se) FAIL("capture start failed: %s", se.localizedDescription.UTF8String);
    st_stream = 1;
    settle_until = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + 8000000000ull;
    adapt_seen = 0; adapt_calm = clock_gettime_nsec_np(CLOCK_UPTIME_RAW); late_printed = late_n = 0; late_last_cap = 0; late_bus = late_host = 0;
    printf("virtual display %u is live\n", vid); fflush(stdout);
    return 0;
}

// ---------------- watchdog ----------------
static unsigned long tk_last = 0;
static int tk_stalled = 0, tk_attempts = 0;
static void log_chip_regs(const char *what) {
    io_err = 0;
    uint32_t a = fl_rd(0x8000), b = fl_rd(0x801C), c = fl_rd(R_PXCLK), d = fl_rd(R_ACLK);
    printf("  %s: 0x8000=0x%08x 0x801C=0x%08x PXCLK=0x%08x ACLK=0x%08x%s\n", what, a, b, c, d, io_err ? " (register read failed)" : "");
    io_err = 0;
}


// Night Shift is not applied through the gamma tables, so ask CoreBrightness. Returns per-channel gains (1 = no tint).
typedef struct { int hour, minute; } NSTime;
typedef struct { char active, enabled, sunSchedulePermitted; int mode; NSTime from, to; unsigned long long disableFlags; char available; } NSStatus;
static void night_shift_gains(float g[3]) {
    static id client; static int tried;
    g[0] = g[1] = g[2] = 1;
    if (!tried) {
        tried = 1;
        dlopen("/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness", RTLD_NOW);
        Class c = NSClassFromString(@"CBBlueLightClient");
        if (c) client = [[c alloc] init];
    }
    if (!client) return;
    NSStatus st; memset(&st, 0, sizeof st);
    if (!((BOOL (*)(id, SEL, NSStatus *))objc_msgSend)(client, NSSelectorFromString(@"getBlueLightStatus:"), &st) || !st.enabled || !st.active) return;
    float strength = 1, cct = 2700;
    ((BOOL (*)(id, SEL, float *))objc_msgSend)(client, NSSelectorFromString(@"getStrength:"), &strength);
    ((BOOL (*)(id, SEL, float *))objc_msgSend)(client, NSSelectorFromString(@"getCCT:"), &cct);
    if (cct < 1000 || cct > 6500) return;
    float t = cct / 100.f;                                      // black-body approximation, relative to a 6500 K white
    float r = 1.0f, gg = fminf(1.f, fmaxf(0.f, (99.4708f * logf(t) - 161.1196f) / 255.f)), bb = t >= 66 ? 1.f : fminf(1.f, fmaxf(0.f, (138.5177f * logf(t - 10) - 305.0448f) / 255.f));
    strength = fminf(1.f, fmaxf(0.f, strength));
    g[0] = 1 + strength * (r - 1); g[1] = 1 + strength * (gg - 1); g[2] = 1 + strength * (bb - 1);
}

// The tint comes from f.lux style gamma tables on the virtual display and from Night Shift. A tint that
// reads as neutral for a moment (the other app re-applying it) is not switched off until it stays neutral.
static void update_tint(void) {
    if (!vdisplay) return;
    static int neutral_polls;
    float gain[3] = {1, 1, 1};
    CGGammaValue r[256], g[256], b[256]; uint32_t cnt = 0;
    if (!CGGetDisplayTransferByTable(vdisplay.displayID, 256, r, g, b, &cnt) && cnt) { gain[0] = r[cnt-1]; gain[1] = g[cnt-1]; gain[2] = b[cnt-1]; }
    float ns[3]; night_shift_gains(ns);
    for (int k = 0; k < 3; k++) gain[k] *= ns[k];
    int tinted = gain[0] < 0.99f || gain[1] < 0.99f || gain[2] < 0.99f;
    if (!tinted && tint_on && ++neutral_polls < 8) return;       // wait about 2 s before dropping the tint
    if (tinted) neutral_polls = 0;
    tint_r = (uint8_t)fminf(255.f, gain[0] * 256.f); tint_g = (uint8_t)fminf(255.f, gain[1] * 256.f); tint_b = (uint8_t)fminf(255.f, gain[2] * 256.f);
    if (tinted != tint_on) { printf("colour tint %s (R %.2f G %.2f B %.2f)\n", tinted ? "on" : "off", gain[0], gain[1], gain[2]); fflush(stdout); }
    tint_on = tinted;
}

// Adaptive buffering: a late frame is a visible flash, so deepen the queue at once and relax after 90 quiet seconds.
static void set_level(int n) {
    buf_level = n; active_slots = 4 + n;
    scfg.queueDepth = 3 + n;
    [stream updateConfiguration:scfg completionHandler:^(NSError *e) { if (e) printf("could not change the capture queue: %s\n", e.localizedDescription.UTF8String); }];
}
static void report_late(void) {              // runs on the engine thread: printing from the USB thread could delay it
    if (late_n - late_printed > 32) late_printed = late_n - 32;
    uint64_t nowns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    for (; late_printed < late_n; late_printed++) {
        struct late_rec r = late_ring[late_printed % 32];
        if (comp_seq < r.seq + 8 && nowns - r.at < 500000000ull) break;      // wait until the frames after it are in the trace
        // The chip scans out one frame per 16.7 ms. With N frames queued it can bridge a completion gap of about (N-1) frames;
        // a longer gap is a real stall (the chip had nothing to show), a shorter one is only a late completion report.
        int real = r.gap_ms > (r.active - 1) * 16.667f;
        if (real) late_bus++; else late_host++;
        printf("late frame: %.0f ms gap, %d of %d frames queued -> %s; %lu new captures since the last one; frame %u KB (real stalls %lu, report-only %lu so far)\n",
               r.gap_ms, r.inflight, r.active, real ? "REAL STALL: longer than the queued frames can cover" : "report only: the chip still had queued frames",
               r.cap - late_last_cap, r.kb, late_bus, late_host);
        late_last_cap = r.cap;
        int near = 0; unsigned from = chip_n > 64 ? chip_n - 64 : 0; uint8_t b = 0;
        for (unsigned k = from; k < chip_n; k++) { struct chip_ev e = chip_ring[k % 64]; if ((e.at > r.at ? e.at - r.at : r.at - e.at) < 300000000ull) { near++; b = e.byte; } }
        if (intr_claimed) printf("  chip report within 300 ms: %s", near ? "yes" : "none"), near ? printf(" (%d, last byte 0x%02x)\n", near, b) : printf("\n");
        {   // the frames around it: offset:gap since the previous completion / time the transfer took, in ms
            char tb[700]; int n = snprintf(tb, sizeof tb, "  trace gap/transfer ms:");
            for (long o = -6; o <= 8; o++) {
                long s = (long)r.seq + o;
                if (s < 1 || (unsigned long)s >= comp_seq || comp_seq - (unsigned long)s >= 1000) continue;
                struct trace_rec *a = &trace_ring[s % 1024], *p = &trace_ring[(s - 1) % 1024];
                n += snprintf(tb + n, sizeof tb - n, " %+ld:%.1f/%.1f", o, (a->done - p->done) / 1e6, (a->done - a->sub) / 1e6);
            }
            printf("%s\n", tb);
            char eb[500]; int m = snprintf(eb, sizeof eb, "  events thread:");
            unsigned from = ev_n > 256 ? ev_n - 256 : 0;
            for (unsigned k = from; k < ev_n && m < 440; k++) {
                struct ev_rec e = ev_ring[k % 256];
                if (e.ret + 100000000ull < r.at || e.ret > r.at + 30000000ull) continue;
                m += snprintf(eb + m, sizeof eb - m, " [%+.0f ms: waited %.1f ms, %d done, resubmit max %u us]", ((double)e.ret - (double)r.at) / 1e6, (e.ret - e.enter) / 1e6, e.cbs, e.submit_us);
            }
            printf("%s\n", eb);
        }
        fflush(stdout);
    }
    for (; chip_printed < chip_n; chip_printed++) { struct chip_ev e = chip_ring[chip_printed % 64]; printf("chip event: byte 0x%02x (%lu so far)\n", e.byte, chip_total); }
    fflush(stdout);
}
// ---- chip diagnostics (FL_CHIPDIAG / FL_STARVE): do the chip's own reports ever show up, and what do its status registers say?
static unsigned diag_seen = 0, diag_ticks = 0;
static void starve_once(void) {
    uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    printf("starve test: stopping new frames\n"); fflush(stdout);
    paused = 1;
    for (int i = 0; i < 100 && inflight > 0; i++) usleep(5000);
    uint64_t drained = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    usleep(150000);
    uint64_t idle = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    paused = 0;
    for (int i = 0; i < nslots; i++) { if (i < active_slots) { slots[i].parked = 0; submit_pair(&slots[i]); } else slots[i].parked = 1; }
    printf("starve test: the queue drained in %.0f ms, then the link sat idle for %.0f ms; resumed\n", (drained - t0) / 1e6, (idle - drained) / 1e6);
    fflush(stdout);
}
// Which display events happen when it flickers? Log changes to the display layout, the display the Dock is on and any
// full-screen window (the logs otherwise say nothing about the Dock or a video going full screen).
static char ev_sig[600];
static void events_poll(void) {
    uint32_t ids[8], cnt = 0; CGGetActiveDisplayList(8, ids, &cnt);
    char sig[600]; int n = 0; sig[0] = 0;
    CGRect bd[8];
    for (uint32_t i = 0; i < cnt; i++) {
        bd[i] = CGDisplayBounds(ids[i]);
        n += snprintf(sig + n, sizeof sig - n, "display %u %.0fx%.0f at %.0f,%.0f%s%s; ", ids[i], bd[i].size.width, bd[i].size.height, bd[i].origin.x, bd[i].origin.y,
                      CGDisplayIsMain(ids[i]) ? " (main)" : "", CGDisplayIsInMirrorSet(ids[i]) ? " (mirrored)" : "");
    }
    CFArrayRef wl = CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID);
    for (CFIndex i = 0; wl && i < CFArrayGetCount(wl) && n < 520; i++) {
        NSDictionary *w = (__bridge NSDictionary *)CFArrayGetValueAtIndex(wl, i);
        CGRect r; if (!CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)w[(id)kCGWindowBounds], &r)) continue;
        NSString *owner = w[(id)kCGWindowOwnerName]; int layer = [w[(id)kCGWindowLayer] intValue];
        for (uint32_t k = 0; k < cnt; k++) {
            if (layer == 0 && CGRectEqualToRect(r, bd[k]) && ![owner isEqualToString:@"Window Server"])
                n += snprintf(sig + n, sizeof sig - n, "full-screen window of %s on display %u; ", owner.UTF8String, ids[k]);
            if ([owner isEqualToString:@"Dock"] && layer > 0 && r.size.width > 100 && r.size.width < bd[k].size.width && r.size.height < 200 && CGRectContainsPoint(bd[k], CGPointMake(CGRectGetMidX(r), CGRectGetMidY(r))))
                n += snprintf(sig + n, sizeof sig - n, "Dock on display %u; ", ids[k]);
        }
    }
    if (wl) CFRelease(wl);
    if (strcmp(sig, ev_sig)) { snprintf(ev_sig, sizeof ev_sig, "%s", sig); printf("screen event: %s\n", sig); fflush(stdout); }
}
static void diag_poll(void) {
    if (!chipdiag && !starve_test) return;
    events_poll();
    diag_ticks++;
    if (chipdiag && intr_claimed && !io_err) {
        uint32_t v = fl_rd(0x801C);
        if (v != diag_801c) { printf("chip 0x801C changed: 0x%08x -> 0x%08x\n", diag_801c, v); diag_801c = v; fflush(stdout); }
        if (chip_n != diag_seen) { diag_seen = chip_n; printf("chip status 0x8000 after an event = 0x%08x\n", fl_rd(0x8000)); fflush(stdout); }
    }
    if (starve_test && diag_ticks >= 40 && (diag_ticks - 40) % 80 == 0 && running && !paused) starve_once();
}
// A stall: save the frame that was stuck, so it can be looked at or replayed.
static void dump_stalled(int n) {
    if (!compressed || n > 8) return;
    struct slot *oldest = NULL; int infl = 0;
    for (int i = 0; i < nslots; i++) if (slots[i].t_sub) { infl++; if (!oldest || slots[i].t_sub < oldest->t_sub) oldest = &slots[i]; }
    if (!oldest) { printf("  stalled frame: none in flight\n"); return; }
    unsigned len = buflen[oldest->buf]; uint64_t age = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - oldest->t_sub;
    NSString *p = [NSString stringWithFormat:@"%@/Library/Logs/FL2000-stall-%d.bin", NSHomeDirectory(), n];
    FILE *f = fopen(p.UTF8String, "wb");
    if (f) { fwrite(bufs[oldest->buf], 1, len, f); fclose(f); }
    printf("  stalled frame: %d in flight, oldest %u KB stuck for %.0f ms, saved to %s\n", infl, len / 1024, age / 1e6, f ? p.UTF8String : "(could not write)");
}
static uint64_t summary_at = 0; static unsigned long summary_real = 0, summary_rep = 0;
static void periodic_summary(void) {      // one line every 5 minutes: how often the frames were late, and the display delay
    uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    if (!summary_at) { summary_at = now; return; }
    if (now - summary_at < 300000000000ull) return;
    double lavg, lmax; unsigned long ln; fl_latency_stats(&lavg, &lmax, &ln);
    unsigned long j20; fl_jitter_stats(&j20);
    printf("5-minute summary: %lu real stalls, %lu report-only late frames, %lu completion gaps over 20 ms; depth %d; display delay capture->sent avg %.0f ms, worst %.0f ms (+~17 ms scan-out)\n",
           late_bus - summary_real, late_host - summary_rep, j20, active_slots, lavg, lmax);
    summary_real = late_bus; summary_rep = late_host; summary_at = now; fflush(stdout);
}
static void adapt_buffering(void) {
    report_late();
    periodic_summary();
    diag_poll();
    uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    if (late_events != adapt_seen) {
        adapt_seen = late_events; adapt_calm = now;
        if (buf_mode == 2 && !depth_fixed && buf_level < 2) { set_level(buf_level + 1); printf("late frame: buffering deepened to %d frames\n", 4 + buf_level); fflush(stdout); }
    } else if (buf_mode == 2 && !depth_fixed && buf_level > 0 && now - adapt_calm > 90000000000ull) {
        adapt_calm = now; set_level(buf_level - 1); printf("calm for 90 s: buffering relaxed to %d frames\n", 4 + buf_level); fflush(stdout);
    }
    for (int i = 0; i < active_slots; i++)                          // wake any spare slot that is now needed
        if (slots[i].parked && running && !paused) { slots[i].parked = 0; submit_pair(&slots[i]); }
}

int fl_tick(void) {
    if (!running) return 0;
    adapt_buffering();
    ++tint_poll;
    update_tint();                                        // every 250 ms: Night Shift slider changes follow almost at once
    if (tint_poll > 12 && tint_poll % 4 == 1 && vdisplay) {      // did the user pick another resolution in Displays settings?
        CGDisplayModeRef dm = CGDisplayCopyDisplayMode(vdisplay.displayID);
        if (dm) {
            unsigned w = (unsigned)CGDisplayModeGetWidth(dm), hh = (unsigned)CGDisplayModeGetHeight(dm);
            unsigned hz = (unsigned)(CGDisplayModeGetRefreshRate(dm) + 0.5);
            CGDisplayModeRelease(dm);
            if (w != W || hh != H || (hz && hz != cur_hz))
                for (int k = 0; k < navail; k++)
                    if (avail[k].hd == w && avail[k].vd == hh && (!hz || mode_hz(&avail[k]) == hz)) { snprintf(req_mode, sizeof req_mode, "%s", avail[k].name); printf("resolution changed to %s in Displays settings\n", req_mode); return -3; }
        }
    }
    if (dev_gone) return -1;
    if (cap_dead) return -2;
    if (frames_done != tk_last) {
        if (tk_waiting) { printf("  stall ended by itself after about %d ms with no restart\n", tk_stalled * 250); log_chip_regs("chip after recovery"); fflush(stdout); tk_waiting = 0; }
        if (tk_stalled && tk_attempts) { printf("  recovered (attempt %d)\n", tk_attempts); fflush(stdout); }
        tk_last = frames_done; tk_stalled = 0; tk_attempts = 0;
        return 0;
    }
    tk_stalled++;
    if (wait_ticks && tk_stalled == 2 && !tk_attempts) {
        stall_events++; tk_waiting = 1;
        printf("  !! USB stall #%d; watching the chip for %d s before restarting\n", stall_events, wait_ticks / 4); dump_stalled(stall_events);
        log_chip_regs("chip at stall"); fflush(stdout);
        return 0;
    }
    if (tk_waiting && tk_stalled < 2 + wait_ticks) {
        if ((tk_stalled - 2) % 4 == 0) { char w[48]; snprintf(w, sizeof w, "chip %d s into the stall", (tk_stalled - 2) / 4); log_chip_regs(w); fflush(stdout); }
        return 0;
    }
    if (tk_waiting) { tk_waiting = 0; printf("  no recovery in %d s; restarting the stream\n", wait_ticks / 4); log_chip_regs("chip before restart"); stall_counted = 1; }
    if (tk_stalled >= 2 && (tk_stalled - 2) % 4 == 0 && tk_attempts < 8) {
        if (!tk_attempts && !stall_counted) { stall_events++; printf("  !! USB stall #%d; restarting stream\n", stall_events); dump_stalled(stall_events); }
        stall_counted = 0;
        tk_attempts++;
        io_err = 0;
        fl_upd(R_PXCLK, 1u << 12, 1u << 12);     // clear the line-buffer flags
        if (io_err) return -1;
        restart_stream();
        fflush(stdout);
    }
    if (tk_stalled > 80) return -2;               // 20 s without a frame: ask for a full restart
    return 0;
}

void fl_stats(unsigned long *sent, unsigned long *cap_frames, unsigned long *usb_errors, int *stalls) {
    if (sent) *sent = frames_done;
    if (cap_frames) *cap_frames = captured;
    if (usb_errors) *usb_errors = stream_errors;
    if (stalls) *stalls = stall_events;
}
