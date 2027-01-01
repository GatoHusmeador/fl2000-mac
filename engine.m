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
#include <math.h>
#import <Foundation/Foundation.h>
#import <objc/message.h>
#import <dlfcn.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <Metal/Metal.h>
#import <IOKit/IOKitLib.h>
#import <DiskArbitration/DiskArbitration.h>
#include <sys/time.h>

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

// A single failed register access used to abort the whole start, while the adapter went on taking frames (#96).
// Each failure is now logged with enough to tell why, and tried again.
#define REG_TRIES 4
static const unsigned reg_wait_ms[REG_TRIES - 1] = { 2, 20, 200 };
static int reg_retry(int r, int attempt) { return r != 4 && r != LIBUSB_ERROR_NO_DEVICE && attempt < REG_TRIES; }
static unsigned diag_ms(void);
static volatile unsigned long frames_done;
static int usb_at = -1;                        // bus << 8 | address of the adapter, 0 = not there
static unsigned reg_glitches, eject_asks;      // failed register attempts and drive eject requests, counted for the recovery line
static unsigned fail_count, fail_glitches, fail_ejects; static uint64_t fail_since; static int fail_at; static char fail_last[160];
static void note_failed_start(const char *why) {
    if (!fail_count++) { fail_since = clock_gettime_nsec_np(CLOCK_UPTIME_RAW); fail_at = usb_at; fail_ejects = eject_asks; fail_glitches = reg_glitches; }
    snprintf(fail_last, sizeof fail_last, "%s", why);
    printf("diag: failed start %u since the last good one: %s; adapter at bus %d address %d\n", fail_count, why, usb_at >> 8, usb_at & 255);
}
static void note_good_start(void) {
    if (!fail_count) return;
    printf("diag: recovered after %u failed start(s) over %.1f s (last: %s); adapter %s (bus %d address %d, was %d/%d); "
           "drive eject requests in between: %u; failed register attempts in between: %u\n", fail_count,
           (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - fail_since) / 1e9, fail_last,
           usb_at == fail_at ? "stayed on the same connection" : "came back on a new connection",
           usb_at >> 8, usb_at & 255, fail_at >> 8, fail_at & 255, eject_asks - fail_ejects, reg_glitches - fail_glitches);
    fail_count = 0;
}
static int reg_xfer(int read, uint16_t reg, unsigned char *b) {
    int r = 0, attempt = 0;
    for (;;) {
        uint64_t t = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        r = libusb_control_transfer(h, read ? 0xC0 : 0x40, read ? 0x40 : 0x41, 0, reg, b, 4, 1000);
        attempt++;
        if (r == 4) break;
        reg_glitches++;
        fprintf(stderr, "%s 0x%04x failed (%d)\n", read ? "read" : "write", reg, r);
        printf("diag: +%u ms register %s 0x%04x attempt %d of %d: %s after %.1f ms; %lu frames sent\n", diag_ms(),
               read ? "read" : "write", reg, attempt, REG_TRIES, r < 0 ? libusb_error_name(r) : "short transfer",
               (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t) / 1e6, frames_done);
        if (!reg_retry(r, attempt)) break;
        usleep(reg_wait_ms[attempt - 1] * 1000);
    }
    if (r != 4 && r != LIBUSB_ERROR_NO_DEVICE) {      // is it this register, the whole control pipe, or the video too?
        unsigned char o[4];
        unsigned long before = frames_done;
        int other = libusb_control_transfer(h, 0xC0, 0x40, 0, 0x8004, o, 4, 200);
        usleep(500000);
        printf("diag: +%u ms after giving up: another register (0x8004) %s; %lu frames completed in the next 500 ms\n", diag_ms(),
               other == 4 ? "answers" : other < 0 ? libusb_error_name(other) : "short transfer", frames_done - before);
    }
    if (attempt > 1) printf("diag: +%u ms register %s 0x%04x %s after %d attempts; %lu frames sent\n", diag_ms(),
                            read ? "read" : "write", reg, r == 4 ? "recovered" : "gave up", attempt, frames_done);
    fflush(stdout);
    return r;
}
static uint32_t fl_rd(uint16_t reg) {
    if (io_err) return 0;
    unsigned char b[4];
    if (reg_xfer(1, reg, b) != 4) { io_err = 1; return 0; }
    return b[0] | b[1] << 8 | b[2] << 16 | (uint32_t)b[3] << 24;
}
static void fl_wr(uint16_t reg, uint32_t v) {
    if (io_err) return;
    if (verbose) printf("    W 0x%04x <- 0x%08x\n", reg, v);
    unsigned char b[4] = {v, v >> 8, v >> 16, v >> 24};
    if (reg_xfer(0, reg, b) != 4) io_err = 1;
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
// Some HDMI adapters have no IT66121: the FL2000's own VGA output feeds a separate VGA-to-HDMI converter that needs no
// set-up. Returns 1 if a chip answers at the bridge address (*id = its first four bytes), 0 if none does.
static int has_bridge = 1;
static int bridge_probe(uint32_t *id) {
    for (int attempt = 0; attempt < 3 && !io_err; attempt++) {
        if (attempt) usleep(100000);
        fl_wr(R_I2C_SC, SC_DETECT_BITS | BRIDGE | (1u << 7));
        uint32_t st = 0;
        for (int i = 0; i < 200 && !io_err; i++) { usleep(5000); st = fl_rd(R_I2C_SC); if (st & SC_DONE) break; }
        if (!io_err && (st & SC_DONE) && !(st & SC_STATUS)) { *id = fl_rd(R_I2C_RD); return !io_err; }
    }
    return 0;
}
// The adapter carries a small USB drive with its installers. macOS mounts it, so eject it. It is found through the USB
// registry, never through its mounted folder: looking at files there makes macOS ask the user for access (#21).
static int installer_media(io_service_t m) {                // is this disk the adapter's drive?
    const IOOptionBits up = kIORegistryIterateRecursively | kIORegistryIterateParents;
    NSNumber *vid = CFBridgingRelease(IORegistryEntrySearchCFProperty(m, kIOServicePlane, CFSTR("idVendor"), NULL, up));
    NSNumber *pid = CFBridgingRelease(IORegistryEntrySearchCFProperty(m, kIOServicePlane, CFSTR("idProduct"), NULL, up));
    NSNumber *size = CFBridgingRelease(IORegistryEntryCreateCFProperty(m, CFSTR("Size"), NULL, 0));
    return vid.unsignedIntValue == 0x1d5c && pid.unsignedIntValue == 0x2000 && size.unsignedLongLongValue <= (32ull << 20);
}
static NSString *installer_disk(void) {                     // e.g. "disk4", or nil
    CFMutableDictionaryRef match = IOServiceMatching("IOMedia");
    CFDictionarySetValue(match, CFSTR("Whole"), kCFBooleanTrue);
    io_iterator_t it = 0;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, match, &it)) return nil;    // consumes match
    NSString *found = nil;
    for (io_service_t m; !found && (m = IOIteratorNext(it)); IOObjectRelease(m)) {
        if (installer_media(m))
            found = CFBridgingRelease(IORegistryEntryCreateCFProperty(m, CFSTR("BSD Name"), NULL, 0));
    }
    IOObjectRelease(it);
    return found;
}
// Mounted means macOS has put a volume on it. Asked of DiskArbitration, which does not read the drive.
static int disk_mounted(NSString *disk) {
    DASessionRef ds = DASessionCreate(NULL); if (!ds) return 0;
    DADiskRef d = DADiskCreateFromBSDName(NULL, ds, disk.UTF8String);
    CFDictionaryRef desc = d ? DADiskCopyDescription(d) : NULL;
    int mounted = desc && CFDictionaryGetValue(desc, kDADiskDescriptionVolumePathKey) != NULL;
    if (desc) CFRelease(desc);
    if (d) CFRelease(d);
    CFRelease(ds);
    return mounted;
}
// Ejecting while the adapter is being set up, or ejecting a drive that is already gone, stops the pixel stream on a USB 2.0
// link. So it is done once the picture is up (fl_tick), and only if the volume is mounted. Ejecting a running stream is harmless.
static int drive_checked;
static void hide_drive(void) {
    drive_checked = 1;
    NSString *disk = installer_disk();
    if (!disk || !disk_mounted(disk)) return;                // not there, or already ejected
    NSTask *t = [[NSTask alloc] init]; t.executableURL = [NSURL fileURLWithPath:@"/usr/sbin/diskutil"]; t.arguments = @[@"eject", disk];
    t.standardOutput = [NSPipe pipe]; t.standardError = [NSPipe pipe];
    t.terminationHandler = ^(NSTask *done) {                 // not waited for: macOS has taken over a minute to give up (#21)
        printf("adapter's installer drive: %s\n", done.terminationStatus ? "could not eject" : "ejected"); fflush(stdout);
    };
    if (![t launchAndReturnError:nil]) { printf("adapter's installer drive: could not eject\n"); fflush(stdout); }
}


// Before a start (#90, #96): a stream that runs while macOS is still busy with this drive can be dead from the start, or
// the adapter drops off USB. So the app refuses the mount (fl_drive_watch): macOS asks only once it has finished reading
// the drive, which makes the question the signal to start. A drive that is mounted anyway is ejected first.
#define DRIVE_APPEAR_CAP_MS 4000         // no drive at all by then: start without it
#define DRIVE_BUSY_CAP_MS 30000          // a drive macOS has not finished with: one read took 11 s after a wake
#define DRIVE_EJECT_CAP_MS 30000         // and if an eject still runs by then: one took 21 s after a wake
#define DRIVE_SETTLE_MS 1000             // after the eject or the refusal
enum { DRIVE_WAIT, DRIVE_EJECT, DRIVE_GO };
enum { EJECT_NONE, EJECT_RUNNING, EJECT_DONE };
// since_ms: time since the eject finished, or since the mount was refused.
static int drive_step(int fresh, int present, int mounted, int refused, int eject, uint64_t waited_ms, uint64_t since_ms) {
    if (eject == EJECT_RUNNING) return waited_ms >= DRIVE_EJECT_CAP_MS ? DRIVE_GO : DRIVE_WAIT;
    if (eject == EJECT_DONE) return since_ms >= DRIVE_SETTLE_MS ? DRIVE_GO : DRIVE_WAIT;
    if (mounted) return DRIVE_EJECT;
    if (refused) return since_ms >= DRIVE_SETTLE_MS ? DRIVE_GO : DRIVE_WAIT;
    if (!fresh) return DRIVE_GO;                       // at launch: macOS finished with it long ago
    return waited_ms < (present ? DRIVE_BUSY_CAP_MS : DRIVE_APPEAR_CAP_MS) ? DRIVE_WAIT : DRIVE_GO;
}
static uint64_t drive_ms(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000000; }
// Wall clock to the millisecond, to line these up with the macOS log.
static void drive_log(uint64_t attached, const char *what) {
    struct timeval tv; gettimeofday(&tv, NULL); struct tm tm; localtime_r(&tv.tv_sec, &tm);
    printf("diag: drive %02d:%02d:%02d.%03d +%llu ms %s\n", tm.tm_hour, tm.tm_min, tm.tm_sec, (int)(tv.tv_usec / 1000),
           attached ? (unsigned long long)(drive_ms() - attached) : 0ull, what);
    fflush(stdout);
}
static uint64_t usb_entry_id(void) {                        // new on every attach, 0 = not found
    CFMutableDictionaryRef match = IOServiceMatching("IOUSBHostDevice");
    io_iterator_t it = 0;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, match, &it)) return 0;
    uint64_t id = 0;
    for (io_service_t d; !id && (d = IOIteratorNext(it)); IOObjectRelease(d)) {
        NSNumber *vid = CFBridgingRelease(IORegistryEntryCreateCFProperty(d, CFSTR("idVendor"), NULL, 0));
        NSNumber *pid = CFBridgingRelease(IORegistryEntryCreateCFProperty(d, CFSTR("idProduct"), NULL, 0));
        if (vid.unsignedIntValue == 0x1d5c && pid.unsignedIntValue == 0x2000) IORegistryEntryGetRegistryEntryID(d, &id);
    }
    IOObjectRelease(it);
    return id;
}
static volatile int eject_state;
static volatile uint64_t eject_done_ms, eject_id;
static volatile uint64_t refused_ms, refused_id;
static DADissenterRef refuse_mount(DADiskRef disk, void *context) {
    io_service_t m = DADiskCopyIOMedia(disk);
    int ours = m && installer_media(m);
    if (m) IOObjectRelease(m);
    if (!ours) return NULL;                                  // every other disk mounts as usual
    refused_ms = drive_ms(); refused_id = usb_entry_id();
    drive_log(0, "mount refused");
    return DADissenterCreate(kCFAllocatorDefault, kDAReturnNotPermitted, CFSTR("The adapter's installer drive is left unmounted"));
}
static DADissenterRef note_eject(DADiskRef disk, void *context) {   // logging only: whoever asks is let through
    io_service_t m = DADiskCopyIOMedia(disk);
    if (m && installer_media(m)) { eject_asks++; printf("diag: an eject of the installer drive was asked for\n"); fflush(stdout); }
    if (m) IOObjectRelease(m);
    return NULL;
}
void fl_drive_watch(void) {
    static DASessionRef session;
    if (session || !(session = DASessionCreate(kCFAllocatorDefault))) return;
    DARegisterDiskMountApprovalCallback(session, NULL, refuse_mount, NULL);
    DARegisterDiskEjectApprovalCallback(session, NULL, note_eject, NULL);
    DASessionSetDispatchQueue(session, dispatch_queue_create("fl2000.drive", NULL));
}
int fl_drive_clear(void) {
    static uint64_t seen_id, attached; static int fresh, saw_disk, saw_mount, told;
    uint64_t id = usb_entry_id();
    if (!id) return 1;                                      // fl_start() reports a missing adapter
    if (id != seen_id) {
        fresh = seen_id != 0;                               // at launch the adapter may have been here for hours
        seen_id = id; attached = drive_ms(); eject_id = id; eject_state = EJECT_NONE; saw_disk = saw_mount = told = 0;
        drive_log(attached, fresh ? "new attach" : "adapter already attached");
    }
    NSString *disk = installer_disk();
    if (disk && !saw_disk) { saw_disk = 1; drive_log(attached, "disk appeared"); }
    int mounted = disk && disk_mounted(disk);
    if (mounted && !saw_mount) { saw_mount = 1; drive_log(attached, "disk mounted"); }
    uint64_t now = drive_ms();
    int refused = refused_id == id;
    uint64_t since = eject_state == EJECT_DONE ? now - eject_done_ms : refused && now > refused_ms ? now - refused_ms : 0;
    int step = drive_step(fresh, disk != nil, mounted, refused, eject_state, now - attached, since);
    if (step == DRIVE_EJECT) {
        NSTask *t = [[NSTask alloc] init]; t.executableURL = [NSURL fileURLWithPath:@"/usr/sbin/diskutil"]; t.arguments = @[@"eject", disk];
        t.standardOutput = [NSPipe pipe]; t.standardError = [NSPipe pipe];
        uint64_t began = attached;
        t.terminationHandler = ^(NSTask *done) {
            drive_log(began, done.terminationStatus ? "eject failed" : "eject finished");
            printf("adapter's installer drive: %s\n", done.terminationStatus ? "could not eject" : "ejected"); fflush(stdout);
            if (eject_id == id) { eject_done_ms = drive_ms(); eject_state = EJECT_DONE; }
        };
        eject_state = EJECT_RUNNING;
        drive_log(attached, "eject started");
        if (![t launchAndReturnError:nil]) { eject_done_ms = now; eject_state = EJECT_DONE; drive_log(attached, "eject could not run"); }
        return 0;
    }
    if (step == DRIVE_GO && !told) {
        told = 1;
        drive_log(attached, eject_state == EJECT_DONE ? "ready: ejected" : eject_state == EJECT_RUNNING ? "ready: gave up waiting for the eject"
                            : refused ? "ready: mount refused"
                            : fresh ? (disk ? "ready: gave up waiting for macOS to finish with the drive" : "ready: no drive appeared") : "ready: nothing to eject");
    }
    return step == DRIVE_GO;
}

// ---------------- EDID: the monitor's identity block, read through the adapter ----------------
static struct { int valid; char name[16]; unsigned vendor, product, serial, mm_w, mm_h, pref_w, pref_h; double prim[8];
               unsigned vmin, vmax, hmin_khz, hmax_khz, clk_max_mhz; } edid;   // the last five: the monitor range limits (0: none given)
static int ddc_dword(unsigned off, uint32_t *out) {
    fl_wr(R_I2C_SC, SC_DETECT_BITS | 0x50 | (1u << 7) | (off << 8));
    uint32_t st = 0;
    for (int i = 0; i < 100 && !io_err; i++) { usleep(5000); st = fl_rd(R_I2C_SC); if (st & SC_DONE) break; }
    if (io_err || !(st & SC_DONE) || (st & SC_STATUS)) return -1;
    *out = fl_rd(R_I2C_RD);
    return 0;
}
static uint8_t edid_raw[256];
// The monitor range limits descriptor (tag 0xFD) in the base block: the refresh and line rates the monitor accepts.
static void parse_range_limits(void) {
    edid.vmin = edid.vmax = edid.hmin_khz = edid.hmax_khz = edid.clk_max_mhz = 0;
    for (int o = 54; o < 126; o += 18) {
        const uint8_t *d = edid_raw + o;
        if (d[0] || d[1] || d[2] || d[3] != 0xfd) continue;
        unsigned vo = d[4] & 3, ho = (d[4] >> 2) & 3;           // 2: maximum + 255, 3: minimum and maximum + 255
        edid.vmin = d[5] + (vo == 3 ? 255 : 0); edid.vmax = d[6] + (vo >= 2 ? 255 : 0);
        edid.hmin_khz = d[7] + (ho == 3 ? 255 : 0); edid.hmax_khz = d[8] + (ho >= 2 ? 255 : 0);
        edid.clk_max_mhz = d[9] == 0xff ? 0 : d[9] * 10;       // 0xff: not given
        return;
    }
}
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
    parse_range_limits();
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

// The adapter carries a separate USB audio chip (HZD100) wired to the IT66121's I2S input. Our normal output is DVI (no
// infoframes), so nothing reaches the HDMI cable. This switches the bridge to HDMI signalling and sets up 48 kHz stereo
// I2S with an external 256fs clock, following the open Linux IT66121 driver.
static int audio_on = 0;
void fl_set_audio(int on) { audio_on = on; }
int fl_has_bridge(void) { return has_bridge; }
static void it_wr_bank1(unsigned reg, uint8_t v) { it_upd(0x0F, 1, 1); it_wr(reg & 0xff, v); it_upd(0x0F, 1, 0); }
static uint8_t it_rd_bank1(unsigned reg) { it_upd(0x0F, 1, 1); uint8_t v = it_rd(reg & 0xff); it_upd(0x0F, 1, 0); return v; }
static void audio_setup(const char *mode) {
    if (!has_bridge) return;
    // AVI infoframe: RGB, 16:9, full-range RGB (our pixels are full range), the mode's CEA code
    unsigned vic = !strcmp(mode, "1080p") ? 16 : !strcmp(mode, "1080p30") ? 34 : !strcmp(mode, "1080p50") ? 31 : !strcmp(mode, "720p") ? 4 : !strcmp(mode, "480p") ? 1 : 0;
    int wide = !strncmp(mode, "1080p", 5) || !strcmp(mode, "720p");
    uint8_t avi[5] = { 0x10, (uint8_t)(wide ? 0xa8 : 0x88), 0x08, (uint8_t)vic, 0x00 };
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
    {"1080p40", 99000, 1920, 2008, 2052, 2200, 1080, 1084, 1089, 1125, 1, 1},    // 1080p60 timing at two thirds of the clock (fallback only)
    {"1080p50", 148500, 1920, 2448, 2492, 2640, 1080, 1084, 1089, 1125, 1, 1},  // CEA 1080p50 (fallback only)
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
static int usb2 = 0;                        // on a USB 2 link only small modes get a picture (the frames do not fit otherwise)
#define USB2_MAX_PIXELS (1280 * 720)   // USB 2.0 links carry about 40 MB/s: 720p60 at most

static void add_mode(struct mode m) {
    if (usb2 && (m.hd * m.vd > USB2_MAX_PIXELS || mode_hz(&m) > 60)) return;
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

static int builtin_offered(const struct mode *m) {
    return strcmp(m->name, "800x600") && strcmp(m->name, "1080p30") && strcmp(m->name, "1080p40") && strcmp(m->name, "1080p50");
}
static void build_modes(void) {
    navail = 0;
    if (!edid.valid) {                                        // no EDID: the built-in modes
        for (unsigned i = 0; i < sizeof modes / sizeof *modes; i++) if (builtin_offered(&modes[i])) add_mode(modes[i]);
        return;
    }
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
    // The list is what the monitor lists. A built-in timing replaces the matching EDID mode (same size and rate), so names
    // such as "1080p" and saved choices stay the same.
    for (unsigned i = 0; i < sizeof modes / sizeof *modes; i++) {
        const struct mode *m = &modes[i];
        if (!builtin_offered(m)) continue;
        int j = 0;
        while (j < navail && !(avail[j].hd == m->hd && avail[j].vd == m->vd && mode_hz(&avail[j]) == mode_hz(m))) j++;
        if (j < navail) avail[j] = *m;
    }
}
// The last step of the weak-link ladder (needs the least of all outputs): 720p60, or, if the monitor's EDID does not list
// it, the largest listed mode below 720p (60 Hz first). Returns 0 if there is none.
static int last_resort_mode(struct mode *out) {
    for (unsigned i = 0; i < sizeof modes / sizeof *modes; i++) if (!strcmp(modes[i].name, "720p")) *out = modes[i];
    if (!edid.valid) return 1;
    int best = -1;
    for (int i = 0; i < navail; i++) {
        if (avail[i].hd == out->hd && avail[i].vd == out->vd && mode_hz(&avail[i]) == mode_hz(out)) return 1;
        unsigned px = avail[i].hd * avail[i].vd;
        if (px >= out->hd * out->vd) continue;
        if (best < 0) { best = i; continue; }
        unsigned bp = avail[best].hd * avail[best].vd;
        int b60 = mode_hz(&avail[best]) == 60, a60 = mode_hz(&avail[i]) == 60;
        if (a60 != b60 ? a60 : px > bp) best = i;
    }
    if (best < 0) return 0;
    *out = avail[best];
    return 1;
}

// Does the monitor take 1080p at this refresh rate (the weak-link fallback uses 50, 40 and 30 Hz)? 1: yes, 0: no,
// -1: not known (no EDID). Yes if its mode list has it, or its range limits cover the built-in timing for that rate.
static int monitor_takes(unsigned hz) {
    if (!edid.valid) return -1;
    for (int i = 0; i < navail; i++) if (avail[i].hd == 1920 && avail[i].vd == 1080 && mode_hz(&avail[i]) == hz) return 1;
    if (!edid.vmax) return 0;
    char name[16]; snprintf(name, sizeof name, "1080p%u", hz);
    for (unsigned i = 0; i < sizeof modes / sizeof *modes; i++) {
        const struct mode *m = &modes[i];
        if (strcmp(m->name, name)) continue;
        unsigned khz = (m->clock_khz + m->ht / 2) / m->ht;     // line rate
        return hz >= edid.vmin && hz <= edid.vmax && khz >= edid.hmin_khz && khz <= edid.hmax_khz
               && (!edid.clk_max_mhz || m->clock_khz <= edid.clk_max_mhz * 1000);
    }
    return 0;
}
// A fallback refresh rate may be used if the monitor takes it. Without an EDID, the saved setting decides.
static int rate_allowed(unsigned hz, int setting) { int t = monitor_takes(hz); return t < 0 ? setting : t; }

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
// "level" 0..4 means 2..6 transfer slots in flight (adaptive starts at 2, short = 4, deep = 6). All slots are always allocated.
static unsigned frames_for_level(int n) { return 2 + (unsigned)n; }
static int capture_depth_for_level(int n) { return n + 1 < 3 ? 3 : n + 1; }   // capture queue: one less than the frames in flight, at least 3
static volatile uint64_t enc_ns, enc_n, enc_max;           // time spent converting/encoding frames
void fl_encode_stats(double *avg_ms, double *max_ms, unsigned long *frames) {
    uint64_t n = enc_n; if (avg_ms) *avg_ms = n ? enc_ns / 1e6 / n : 0; if (max_ms) *max_ms = enc_max / 1e6; if (frames) *frames = n; enc_ns = enc_n = enc_max = 0;
}
static int nslots = 6, buf_mode = 1, buf_level = 4;
static volatile int active_slots = 6;
static volatile unsigned long late_events;
struct late_rec { float gap_ms; int inflight, active; unsigned kb; unsigned long cap; uint64_t at; unsigned long seq; };
static struct late_rec late_ring[32];
static volatile unsigned long late_n; static unsigned long late_printed, late_last_cap, late_bus, late_host;
static uint64_t summary_at; static unsigned long summary_real, summary_rep;   // the 5-minute summary: when it was last printed, and the counts then
static void reset_late_counts(void) { late_printed = late_n = 0; late_last_cap = 0; late_bus = late_host = 0; summary_at = 0; summary_real = summary_rep = 0; }
static unsigned long adapt_seen; static uint64_t adapt_calm;
static volatile uint64_t settle_until;                     // late frames during start-up warm-up do not count
// Color tint: f.lux, Night Shift and friends set a gamma table on the display. The capture is taken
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
static volatile unsigned long stall_counted;    // frames_done + 1 when the fast watchdog last counted a stall, 0 = not yet
static volatile uint64_t t_last_done = 0, fw_restart_at = 0, fw_last_good = 0;

#define MAXCH 16
struct slot { struct libusb_transfer *frame[MAXCH], *zlp; int buf; volatile int parked, busy; volatile uint64_t t_sub; int fresh; };   // busy: transfers in flight
static int nch = 1;                                       // frame chunks per transfer (1 = whole frame in one transfer)
void fl_set_chunks(int n) { nch = n < 1 ? 1 : n > MAXCH ? MAXCH : n; }
static struct slot slots[SLOTS];

static int gpu_on = 0;
static pthread_t events_thread;

static int acquire_latest(void) { pthread_mutex_lock(&mu); int b = latest; users[b]++; pthread_mutex_unlock(&mu); return b; }
static void release_buf(int b) { pthread_mutex_lock(&mu); users[b]--; pthread_mutex_unlock(&mu); }

// Weak-link fallback: when the link cannot carry 1080p60 raw, something has to give: sharpness (720p), speed (1080p at
// a lower refresh rate) or color (16-bit). macOS keeps its 1080p desktop throughout. It only steps down; the next
// fl_start() checks the link again.
#define WEAK_START_FPS 57.0                                 // start-up check: fewer frames a second than this
// While streaming. The first step down from full is taken at the first sign of trouble: three late frames within two
// seconds, or one second below 95% of the refresh rate. Later steps wait for two bad seconds, so that a stray
// hiccup does not walk the picture all the way down.
#define WEAK_FIRST_FRACTION 0.95
#define WEAK_FIRST_GAPS 3
#define WEAK_GAP_NS 2000000000ull
#define WEAK_RUN_FRACTION 0.917                             // later steps: below this, two seconds running
#define WEAK_WARMUP_NS 3000000000ull                        // not judged this long after the capture starts or a switch
#define WEAK_HEADROOM 1.05                                  // a fallback is chosen only if the measured rate exceeds its need by this
#define WEAK_STALL_NS 500000000ull                          // no frame for this long: the stream is stalled, not slow
static int stream_stalled(uint64_t now, uint64_t last_done) { return !last_done || (now > last_done && now - last_done > WEAK_STALL_NS); }
enum { OUT_FULL, OUT_720, OUT_30, OUT_40, OUT_50, OUT_16, OUT_C60, OUT_C50, OUT_C40, OUT_C30, NOUT };
enum { SET_FULL, SET_720, SET_16, NSET };                   // one set of frame buffers per frame size
static const struct out { const char *mode; int set; unsigned bytes_per_pixel, hz; const char *label; int packed; } outs[NOUT] = {   // packed: compressed 24-bit
    { "1080p",   SET_FULL, 3, 60, "1080p" },
    { "720p",    SET_720,  3, 60, "720p" },
    { "1080p30", SET_FULL, 3, 30, "1080p at 30 Hz" },
    { "1080p40", SET_FULL, 3, 40, "1080p at 40 Hz" },
    { "1080p50", SET_FULL, 3, 50, "1080p at 50 Hz" },
    { "1080p",   SET_16,   2, 60, "1080p in 16-bit color" },
    { "1080p",   SET_FULL, 3, 60, "1080p compressed", 1 },
    { "1080p50", SET_FULL, 3, 50, "1080p compressed at 50 Hz", 1 },
    { "1080p40", SET_FULL, 3, 40, "1080p compressed at 40 Hz", 1 },
    { "1080p30", SET_FULL, 3, 30, "1080p compressed at 30 Hz", 1 },
};
static struct mode out_mode[NOUT]; static struct pll out_pll[NOUT]; static int out_ok[NOUT];
static volatile int cur_out = OUT_FULL;
static volatile unsigned out_hz = 60;                       // refresh rate of the signal sent to the monitor
static int weak_give_up = FL_GIVE_UP_SPEED, weak_40, weak_50;
static unsigned desk_w, desk_h;                             // the size of the display macOS sees
static int fb_possible;
static uint8_t *set_bufs[NSET][NBUF];   // the sets not in use
static int cur_set = SET_FULL;
static dispatch_queue_t capq;                               // the capture queue; also used to change buffers safely
static CVPixelBufferRef last_pb;                            // the latest captured picture, used only on the capture queue
static uint64_t chk_at; static unsigned long chk_frames, chk_errors; static int chk_slow, chk_stalls;
static volatile uint64_t weak_from;                         // late frames count from here on
static volatile uint64_t weak_gap_at[WEAK_FIRST_GAPS]; static volatile unsigned long weak_gaps;   // the latest late frames
static void load_set(int n);                                 // defined further down
static void set_level(int n);
static int ignore_edid;
void fl_set_ignore_edid(int on) { ignore_edid = on; }
void fl_set_weak(int give_up, int allow_40, int allow_50) { weak_give_up = give_up; weak_40 = allow_40; weak_50 = allow_50; }
int fl_usb2(void) { return usb2; }
int fl_monitor_lists_rates(void) { return edid.valid; }
const char *fl_weak_link(void) { return cur_out == OUT_FULL ? NULL : outs[cur_out].label; }

// The chip reports events on a 1-byte interrupt endpoint (0x83 on interface 2). Read it and log it so each late frame can be matched with what the chip itself says. Optional: no
// interface 2 just means no chip reports.
#define EP_INT 0x83
struct chip_ev { uint64_t at; uint8_t byte; };
static struct chip_ev chip_ring[64];
static volatile unsigned chip_n = 0, chip_printed = 0;
static unsigned long chip_total = 0;
static unsigned long mon_reports; static int mon_seen;     // reports acted on; a monitor has been seen connected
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
enum { XF_OK, XF_CANCELLED, XF_GONE, XF_ERROR };
static int depth_fixed = 0;
void fl_set_depth(int n) { depth_fixed = n < 2 ? 0 : n > 6 ? 6 : n; }
static void note_status(enum libusb_transfer_status s) {
    if (s == LIBUSB_TRANSFER_NO_DEVICE) dev_gone = 1;
    if (s != LIBUSB_TRANSFER_COMPLETED && s != LIBUSB_TRANSFER_CANCELLED) stream_errors++;
}
static void LIBUSB_CALL frame_cb(struct libusb_transfer *t);
static void frame_done(struct slot *sl, int result);
static void LIBUSB_CALL frame_cb(struct libusb_transfer *t);
static void submit_pair(struct slot *sl) {
    // A slot whose transfers are still in flight is never refilled or resubmitted, whoever asks.
    if (!__sync_bool_compare_and_swap(&sl->busy, 0, 1)) return;
    sl->buf = acquire_latest();
    sl->fresh = !buf_sent[sl->buf]; buf_sent[sl->buf] = 1;
    sl->t_sub = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    unsigned len = buflen[sl->buf], off = 0, per = nch > 1 ? (((len / nch) + 1023) & ~1023u) : len;
    int r = 0, sent = 0;
    for (int k = 0; k < nch && off < len && !r; k++) {
        unsigned cl = (k == nch - 1 || off + per >= len) ? len - off : per;
        libusb_fill_bulk_transfer(sl->frame[k], h, EP_OUT, bufs[sl->buf] + off, cl, frame_cb, sl, 10000);
        r = libusb_submit_transfer(sl->frame[k]);
        if (!r) sent++;
        off += cl;
    }
    if (!r) r = libusb_submit_transfer(sl->zlp);
    if (r) {
        if (r == LIBUSB_ERROR_NO_DEVICE) dev_gone = 1;
        stream_errors++;
        if (!sent) { release_buf(sl->buf); __sync_lock_release(&sl->busy); }
        // Part of the frame is queued and nothing will report when it is done: the slot and its buffer stay taken until the next start.
        else for (int k = 0; k < sent; k++) libusb_cancel_transfer(sl->frame[k]);
        return;
    }
    __sync_fetch_and_add(&inflight, 1);
}
static void LIBUSB_CALL frame_cb(struct libusb_transfer *t) { note_status(t->status); }
static void LIBUSB_CALL zlp_cb(struct libusb_transfer *t) {
    note_status(t->status);
    frame_done(t->user_data, t->status == LIBUSB_TRANSFER_COMPLETED ? XF_OK : XF_CANCELLED);
}
static void frame_done(struct slot *sl, int result) {
    if (result == XF_OK) {
        frames_done++; t_last_done = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        if (fw_restart_at) { printf("  fast watchdog: picture back %.0f ms after the last good frame (restart took %.0f ms)\n", (t_last_done - fw_last_good) / 1e6, (t_last_done - fw_restart_at) / 1e6); fflush(stdout); fw_restart_at = 0; }
        static uint64_t prev;
        uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);     // a frame arriving late (60 Hz = 16.7 ms) is a flash
        unsigned long my_seq = comp_seq;
        trace_ring[my_seq % 1024] = (struct trace_rec){ sl->t_sub, now, buflen[sl->buf] / 1024, (int)inflight };
        comp_seq = my_seq + 1; sl->t_sub = 0;
        if (pthread_equal(pthread_self(), events_thread)) ev_cbs++; else off_thread_cbs++;
        if (sl->fresh && buf_t[sl->buf] && now > buf_t[sl->buf]) { uint64_t l = now - buf_t[sl->buf]; lat_sum += l; lat_n++; if (l > lat_max) lat_max = l; }
        if (prev && now - prev > 1200000000ull / out_hz && frames_done > 120 && now > settle_until) jit20++;
        if (prev && now - prev > 1500000000ull / out_hz && frames_done > 120 && now > settle_until) {
            late_ring[late_n % 32] = (struct late_rec){ (now - prev) / 1e6f, (int)inflight, active_slots, buflen[sl->buf] / 1024, captured, now, my_seq };
            late_n++;
            if ((now - prev) / 1e6 > (active_slots - 1) * 1000.0 / out_hz) late_events++;      // only a gap the queued frames cannot cover is a real stall
        }
        if (prev && now > weak_from && now - prev > 1500000000ull / out_hz) { weak_gap_at[weak_gaps % WEAK_FIRST_GAPS] = now; weak_gaps++; }
        prev = now;
    }
    release_buf(sl->buf);
    __sync_lock_release(&sl->busy);                                 // before inflight, so a drained stream has no busy slot
    __sync_fetch_and_sub(&inflight, 1);
    if (running && !paused && !dev_gone && result == XF_OK) {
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
static void restart_stream(void);
#define FASTWD_MIN_MS 60
static volatile unsigned long fw_armed_at = ~0ul;   // fast watchdog fires only after this many frames
static unsigned fastwd_ms = FASTWD_MIN_MS; static pthread_mutex_t wd_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_t wd_thread; static int st_watchdog;
static void *fast_watchdog(void *arg) {        // restart as soon as no frame has completed for fastwd_ms
    (void)arg;
    while (running) {
        usleep(5000);
        uint64_t last = t_last_done, now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        if (paused || !last || inflight <= 0 || frames_done < fw_armed_at || now - last < (uint64_t)fastwd_ms * 1000000) continue;
        if (pthread_mutex_trylock(&wd_mu)) continue;
        if (t_last_done == last && !paused && running) {
            stall_events++; fw_last_good = last; fw_restart_at = now;
            stall_counted = frames_done + 1;                             // fl_tick() does not count this one again
            printf("  !! USB stall #%d; fast watchdog restarting after %.0f ms without a frame\n", stall_events, (now - last) / 1e6); fflush(stdout);
            fl_upd(R_PXCLK, 1u << 12, 1u << 12);
            restart_stream();
            t_last_done = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);      // give the restart its own full window
            fw_armed_at = frames_done + 30;                              // and half a second of good frames before it may fire again
            weak_from = t_last_done + WEAK_WARMUP_NS; weak_gaps = 0;     // the late frames that follow a restart are not a weak link
        }
        pthread_mutex_unlock(&wd_mu);
    }
    return NULL;
}
// Fill the queue again. A slot that did not finish in time is left alone and marked as parked; adapt_buffering()
// wakes it once its transfers have come back.
static void refill_slots(void) {
    for (int i = 0; i < nslots; i++) {
        if (i >= active_slots) slots[i].parked = 1;
        else if (!(slots[i].parked = slots[i].busy)) submit_pair(&slots[i]);
    }
}
static void restart_stream(void) {
    paused = 1;
    for (int i = 0; i < nslots; i++) { for (int k = 0; k < MAXCH; k++) libusb_cancel_transfer(slots[i].frame[k]); libusb_cancel_transfer(slots[i].zlp); }
    for (int i = 0; i < 1000 && inflight > 0; i++) usleep(1000);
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
    refill_slots();
}

// ---------------- BGRA (macOS) -> wire format: drop alpha, then swap the two dwords of every 8-byte word
static int dither = 1;

// ---------------- compressed format: the chip's 16-bit run-length mode (RGB555) ----------------
// The stream is little-endian 16-bit units:
//   bit 15 set   = one literal pixel (low 15 bits)
//   bit 15 clear = repeat the previous pixel this many more times (max 0x7fff)
// then, like the raw formats, the two dwords of every 8-byte word are swapped.
// A run never costs more than the pixels it replaces, so a frame is never larger than raw 16-bit.
// When frames get large, low color bits are ignored in run matching (slightly lossy).
static const uint16_t match_mask[4] = {0x7fff, 0x7bde, 0x739c, 0x6318};
static int level = 0;
// Dither by row, not by pixel: every pixel on a line gets the same nudge before truncating to
// 5 bits, so band edges are staggered between lines while horizontal runs stay intact.
static int row_dither = 1;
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
// Byte budget, row by row (a USB 2 link cannot carry a busy picture at full detail, and a frame that arrives too
// slowly goes black from that line down). A row that would exceed its share is sent with less horizontal
// detail: blocks of 4, 8 or 16 pixels in one color. Flat rows stay sharp and leave their share for later ones.
static unsigned row_cap = 0;               // bytes per frame to stay within, 0 = off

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

// ---------------- GPU conversion and compression (Metal) ----------------
// Reads the captured IOSurface as a texture (no copy) and writes the wire format straight into the buffer USB sends from.
// Compressed 24-bit (and 15-bit, below) is made the same way as encode24(), in four steps: every piece of a row (RLE_PIECE pixels) is
// run-length coded on its own, the piece sizes are added up, the pieces are packed one after another, and the stream is
// padded and its dwords swapped. A run never crosses a piece, which costs well under 1% in size.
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
"  for(uint i=0;i<4;i++){ uint3 v=px(t,uint2(x+i,y),c); uint n=c.mask?bm[(y&3)*4+((x+i)&3)]:0u; uint r=min(v.x+n/2,255u), g=min(v.y+n/4,255u), bb=min(v.z+n/2,255u);\n"
"    u[i]=((r&0xf8)<<8)|((g&0xfc)<<3)|(bb>>3); }\n"
"  uint base=gid*4; o[base]=u[2];o[base+1]=u[3];o[base+2]=u[0];o[base+3]=u[1]; }\n"
"struct R { uint w, h, S, per_row, nseg, M, unit, cap, share; };\n"
"inline uint emitu(device uchar* o, uint n, uint p, uint len){\n"
"  o[n*3]=p&0xff; o[n*3+1]=(p>>8)&0xff; o[n*3+2]=((p>>17)&0x7f)|0x80; n++; len--;\n"
"  if(len){ o[n*3]=len&0xff; o[n*3+1]=(len>>8)&0xff; o[n*3+2]=(len>>16)&0x7f; n++; }\n"
"  return n; }\n"
// 1: one thread per piece. Same rules as encode24(): pixels equal under a mask join a run, unless the pixel repeats the one
// before it while differing from the run's first (a new flat colour starting).
"kernel void rle1(texture2d<float,access::read> t[[texture(0)]], device uchar* scr[[buffer(0)]], device uint* cnt[[buffer(1)]], constant P& c[[buffer(2)]], constant R& r[[buffer(3)]], uint g[[thread_position_in_grid]]){\n"
"  if(g>=r.nseg) return;\n"
"  uint row=g/r.per_row, x0=(g%r.per_row)*r.S, x1=min(x0+r.S,r.w);\n"
"  device uchar* o=scr+(ulong)g*r.S*3; uint n=0, first=0, prev=0, run=0;\n"
"  for(uint x=x0;x<x1;x++){\n"
"    uint3 v=px(t,uint2(x,row),c); uint p=v.z|(v.y<<8)|((v.x&0xfe)<<16);\n"
"    if(run && !((p^first)&r.M) && !(p!=first && p==prev)){ prev=p; run++; continue; }\n"
"    if(run) n=emitu(o,n,first,run);\n"
"    first=p; run=1; prev=p; }\n"
// the stream has to end on a literal pixel
"  if(g==r.nseg-1 && run>=2){ n=emitu(o,n,first,run-1); n=emitu(o,n,first,1); } else n=emitu(o,n,first,run);\n"
"  cnt[g]=n; }\n"
// 2: running total of the piece sizes, in one threadgroup of 1024
"kernel void rle2(device const uint* cnt[[buffer(0)]], device uint* off[[buffer(1)]], device uint* total[[buffer(2)]], constant R& r[[buffer(3)]], uint tid[[thread_position_in_threadgroup]]){\n"
"  threadgroup uint part[1024]; uint chunk=(r.nseg+1023)/1024, lo=tid*chunk, hi=min(lo+chunk,r.nseg), s=0;\n"
"  for(uint i=lo;i<hi;i++) s+=cnt[i]; part[tid]=s; threadgroup_barrier(mem_flags::mem_threadgroup);\n"
"  for(uint d=1;d<1024;d<<=1){ uint v=tid>=d?part[tid-d]:0; threadgroup_barrier(mem_flags::mem_threadgroup); part[tid]+=v; threadgroup_barrier(mem_flags::mem_threadgroup); }\n"
"  uint base=tid?part[tid-1]:0; for(uint i=lo;i<hi;i++){ off[i]=base; base+=cnt[i]; }\n"
"  if(tid==1023) total[0]=part[1023]; }\n"
// 3: pack the pieces
"kernel void rle3(device const uchar* scr[[buffer(0)]], device const uint* cnt[[buffer(1)]], device const uint* off[[buffer(2)]], device uchar* out[[buffer(3)]], constant R& r[[buffer(4)]], uint g[[thread_position_in_grid]]){\n"
"  if(g>=r.nseg) return; device const uchar* s=scr+(ulong)g*r.S*r.unit; device uchar* d=out+(ulong)off[g]*r.unit; uint n=cnt[g]*r.unit; for(uint i=0;i<n;i++) d[i]=s[i]; }\n"
// 4: pad to 8 bytes with 0x80 and swap the two dwords of every 8-byte word
"kernel void rle4(device uchar* out[[buffer(0)]], device const uint* total[[buffer(1)]], constant R& r[[buffer(2)]], uint g[[thread_position_in_grid]]){\n"
"  uint bytes=total[0]*r.unit, words=(bytes+7)/8; if(g>=words) return; uchar b[8]; for(uint i=0;i<8;i++){ uint k=g*8+i; b[i]=k<bytes?out[k]:0x80; }\n"
"  for(uint i=0;i<4;i++){ out[g*8+i]=b[4+i]; out[g*8+4+i]=b[i]; } }\n"
// A byte budget per frame (the 15-bit format always; the 24-bit one on a slow link) is kept row by row. A row that would
// exceed its share plus what earlier rows saved is sent with less horizontal detail: blocks of 4, then 8, then 16 pixels
// in one color. The GPU does this in three steps: every row is sized at all four detail levels in parallel, one thread
// then walks the rows in order and picks each row's level, and the rows are coded at those levels and packed as above.
// Rows are the pieces here, so the budget is exact. Any width works.
"constant uint rn[4]={0,4,2,6};\n"
"inline uint pix(texture2d<float,access::read> t, uint x, uint y, constant P& c, constant R& r){\n"
"  uint3 v=px(t,uint2(x,y),c);\n"
"  if(r.unit==2){ if(c.mask) v=min(v+rn[y&3],uint3(255)); return ((v.x>>3)<<10)|((v.y>>3)<<5)|(v.z>>3); }\n"
"  return v.z|(v.y<<8)|((v.x&0xfe)<<16); }\n"
// the value every pixel of an aligned block of b has once the rows have been averaged in blocks of 4, then 8, then 16
// (each pass averages the previous result; a block cut short by the end of the row averages what is there)
"inline uint blockv(texture2d<float,access::read> t, uint x0, uint y, uint b, uint e, constant P& c, constant R& r){\n"
"  uint ch[3][16]; bool s=r.unit==2;\n"
"  for(uint i=0;i<e;i++){ uint p=pix(t,x0+i,y,c,r); ch[0][i]=s?p>>10:p&255; ch[1][i]=s?(p>>5)&31:(p>>8)&255; ch[2][i]=s?p&31:(p>>16)&255; }\n"
"  for(uint pass=4;pass<=b;pass<<=1) for(uint xs=0;xs<e;xs+=pass){ uint ee=min(pass,e-xs);\n"
"    for(uint q=0;q<3;q++){ uint sum=0; for(uint i=0;i<ee;i++) sum+=ch[q][xs+i]; uint a=sum/ee; if(!s&&q==2) a&=0xfe; for(uint i=0;i<ee;i++) ch[q][xs+i]=a; } }\n"
"  return s?((ch[0][0]<<10)|(ch[1][0]<<5)|ch[2][0]):(ch[0][0]|(ch[1][0]<<8)|(ch[2][0]<<16)); }\n"
"inline uint emitr(device uchar* o, uint n, uint p, uint len, uint unit){\n"
"  if(unit==2){ uint v=p|0x8000; o[n*2]=v&0xff; o[n*2+1]=v>>8; n++; len--; if(len){ o[n*2]=len&0xff; o[n*2+1]=len>>8; n++; } return n; }\n"
"  o[n*3]=p&0xff; o[n*3+1]=(p>>8)&0xff; o[n*3+2]=((p>>17)&0x7f)|0x80; n++; len--;\n"
"  if(len){ o[n*3]=len&0xff; o[n*3+1]=(len>>8)&0xff; o[n*3+2]=(len>>16)&0x7f; n++; }\n"
"  return n; }\n"
// codes one row at block size b (0 = none); o == null only counts the units
"inline uint rowc(texture2d<float,access::read> t, uint y, uint b, constant P& c, constant R& r, device uchar* o, bool last){\n"
"  uint n=0, first=0, prev=0, run=0; bool w=o!=nullptr;\n"
"  for(uint x=0;x<r.w;){\n"
"    uint e=b?min(b,r.w-x):1u, pv=b?blockv(t,x,y,b,e,c,r):pix(t,x,y,c,r);\n"
"    for(uint k=0;k<e;k++){\n"
"      if(run && !((pv^first)&r.M) && !(pv!=first && pv==prev)){ prev=pv; run++; continue; }\n"
"      if(run){ if(w) n=emitr(o,n,first,run,r.unit); else n+=run>1?2:1; }\n"
"      first=pv; run=1; prev=pv; }\n"
"    x+=e; }\n"
"  if(last && run>=2){ if(w){ n=emitr(o,n,first,run-1,r.unit); n=emitr(o,n,first,1,r.unit); } else n+=(run>2?2:1)+1; }\n"
"  else { if(w) n=emitr(o,n,first,run,r.unit); else n+=run>1?2:1; }\n"
"  return n; }\n"
"kernel void rowsize(texture2d<float,access::read> t[[texture(0)]], device uint* sizes[[buffer(0)]], constant P& c[[buffer(1)]], constant R& r[[buffer(2)]], uint g[[thread_position_in_grid]]){\n"
"  if(g>=r.h*4) return; uint l=g&3; sizes[g]=rowc(t,g>>2,l?(2u<<l):0u,c,r,nullptr,false); }\n"
"kernel void rowlevel(device const uint* sizes[[buffer(0)]], device uint* lvl[[buffer(1)]], constant R& r[[buffer(2)]], uint g[[thread_position_in_grid]]){\n"
"  if(g!=0) return; int credit=int(r.cap/4), u=int(r.unit);\n"
"  for(uint y=0;y<r.h;y++){ uint l=0;\n"
"    if(r.cap){ int sz=int(sizes[y*4]); while(l<3 && sz*u>credit){ l++; sz=int(sizes[y*4+l]); } credit+=int(r.share)-sz*u; if(credit>int(r.cap/4)) credit=int(r.cap/4); }\n"
"    lvl[y]=l; } }\n"
"kernel void rowenc(texture2d<float,access::read> t[[texture(0)]], device uchar* scr[[buffer(0)]], device uint* cnt[[buffer(1)]], device const uint* lvl[[buffer(2)]], constant P& c[[buffer(3)]], constant R& r[[buffer(4)]], uint g[[thread_position_in_grid]]){\n"
"  if(g>=r.h) return; uint l=lvl[g]; cnt[g]=rowc(t,g,l?(2u<<l):0u,c,r,scr+(ulong)g*r.S*r.unit,g==r.h-1); }\n";
#define RLE_PIECE 1024
#define RLE_ROW 2048            // a whole row is one piece when there is a budget (it works row by row)
static id<MTLBuffer> set_gbuf[NSET][NBUF];
static id<MTLDevice> gdev; static id<MTLCommandQueue> gq; static id<MTLComputePipelineState> gp24, gp565, grle[4], grow[3];
static id<MTLBuffer> g_scr, g_cnt, g_off, g_tot, g_sizes, g_lvl;       // compressed 24-bit: piece output, piece sizes, piece offsets, total
static CVMetalTextureCacheRef gtc; static id<MTLBuffer> gbuf[NBUF];
static void gpu_teardown(void) {
    for (int i = 0; i < NBUF; i++) { gbuf[i] = nil; for (int k = 0; k < NSET; k++) set_gbuf[k][i] = nil; }
    if (gtc) { CFRelease(gtc); gtc = NULL; }
    gq = nil; gp24 = gp565 = nil; gdev = nil; gpu_on = 0;
    for (int k = 0; k < 4; k++) grle[k] = nil;
    for (int k = 0; k < 3; k++) grow[k] = nil;
    g_scr = g_cnt = g_off = g_tot = g_sizes = g_lvl = nil;
}
static int gpu_setup(void) {
    gdev = MTLCreateSystemDefaultDevice(); if (!gdev) return 0;
    NSError *e = nil;
    id<MTLLibrary> lib = [gdev newLibraryWithSource:gpu_src options:nil error:&e];
    if (!lib) { printf("GPU: shader build failed: %s\n", e.localizedDescription.UTF8String); return 0; }
    gp24 = [gdev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"raw24"] error:&e];
    gp565 = [gdev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"raw565"] error:&e];
    for (int k = 0; k < 4; k++) {
        grle[k] = [gdev newComputePipelineStateWithFunction:[lib newFunctionWithName:[NSString stringWithFormat:@"rle%d", k + 1]] error:&e];
        if (!grle[k]) return 0;
    }
    static const char *nrow[3] = {"rowsize", "rowlevel", "rowenc"};
    for (int k = 0; k < 3; k++) {
        grow[k] = [gdev newComputePipelineStateWithFunction:[lib newFunctionWithName:[NSString stringWithUTF8String:nrow[k]]] error:&e];
        if (!grow[k]) return 0;
    }
    if (grle[1].maxTotalThreadsPerThreadgroup < 1024) return 0;
    unsigned pieces = ((W + RLE_PIECE - 1) / RLE_PIECE) * H;           // sizes only step down while streaming
    size_t scr = (size_t)pieces * RLE_PIECE * 3, scr15 = (size_t)H * RLE_ROW * 3;
    g_scr = [gdev newBufferWithLength:scr > scr15 ? scr : scr15 options:MTLResourceStorageModeShared];
    g_sizes = [gdev newBufferWithLength:(size_t)H * 16 options:MTLResourceStorageModeShared];
    g_lvl = [gdev newBufferWithLength:(size_t)H * 4 options:MTLResourceStorageModeShared];
    g_cnt = [gdev newBufferWithLength:pieces * 4 options:MTLResourceStorageModeShared];
    g_off = [gdev newBufferWithLength:pieces * 4 options:MTLResourceStorageModeShared];
    g_tot = [gdev newBufferWithLength:16 options:MTLResourceStorageModeShared];
    gq = [gdev newCommandQueue];
    if (!g_scr || !g_sizes || !g_lvl || !g_cnt || !g_off || !g_tot || !gp24 || !gp565 || !gq || CVMetalTextureCacheCreate(NULL, NULL, gdev, NULL, &gtc)) return 0;
    size_t len = ((size_t)W * H * 3 + 16 + 16383) & ~(size_t)16383;
    for (int i = 0; i < NBUF; i++) {
        gbuf[i] = [gdev newBufferWithBytesNoCopy:bufs[i] length:len options:MTLResourceStorageModeShared deallocator:nil];
        if (!gbuf[i]) return 0;
    }
    return 1;
}
static int gpu_convert(CVPixelBufferRef pb, int idx) {
    @autoreleasepool {
        CVMetalTextureRef ct = NULL;
        if (CVMetalTextureCacheCreateTextureFromImage(NULL, gtc, pb, NULL, MTLPixelFormatBGRA8Unorm, W, H, 0, &ct) || !ct) return 0;
        id<MTLTexture> tx = CVMetalTextureGetTexture(ct);
        struct { uint32_t w, h, pad0, pad1; uint32_t t[4]; uint32_t mask, pad2[3]; } P = { W, H, 0, 0, { tint_on ? tint_r : 256u, tint_on ? tint_g : 256u, tint_on ? tint_b : 256u, 0 }, (uint32_t)dither, {0, 0, 0} };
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

// Compressed 24-bit, all on the GPU, into gbuf[idx]. Returns the stream length in bytes, 0 if it failed.
static unsigned gpu_encode24(CVPixelBufferRef pb, int idx) {
    @autoreleasepool {
        CVMetalTextureRef ct = NULL;
        if (CVMetalTextureCacheCreateTextureFromImage(NULL, gtc, pb, NULL, MTLPixelFormatBGRA8Unorm, W, H, 0, &ct) || !ct) return 0;
        id<MTLTexture> tx = CVMetalTextureGetTexture(ct);
        struct { uint32_t w, h, pad0, pad1; uint32_t t[4]; uint32_t mask, pad2[3]; } P = { W, H, 0, 0, { tint_on ? tint_r : 256u, tint_on ? tint_g : 256u, tint_on ? tint_b : 256u, 0 }, 0, {0, 0, 0} };
        unsigned per = (W + RLE_PIECE - 1) / RLE_PIECE, n = per * H;
        uint32_t ch = (0xffu << tol_bits) & 0xff;
        struct { uint32_t w, h, S, per, nseg, M, unit, cap, share; } R = { W, H, RLE_PIECE, per, n, ch | ch << 8 | ch << 16, 3, 0, 0 };
        id<MTLCommandBuffer> cb = [gq commandBuffer];
        id<MTLComputeCommandEncoder> en = [cb computeCommandEncoder];
        [en setComputePipelineState:grle[0]]; [en setTexture:tx atIndex:0]; [en setBuffer:g_scr offset:0 atIndex:0]; [en setBuffer:g_cnt offset:0 atIndex:1];
        [en setBytes:&P length:sizeof P atIndex:2]; [en setBytes:&R length:sizeof R atIndex:3];
        [en dispatchThreads:MTLSizeMake(n, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
        [en setComputePipelineState:grle[1]]; [en setBuffer:g_cnt offset:0 atIndex:0]; [en setBuffer:g_off offset:0 atIndex:1]; [en setBuffer:g_tot offset:0 atIndex:2]; [en setBytes:&R length:sizeof R atIndex:3];
        [en dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1024, 1, 1)];
        [en setComputePipelineState:grle[2]]; [en setBuffer:g_scr offset:0 atIndex:0]; [en setBuffer:g_cnt offset:0 atIndex:1]; [en setBuffer:g_off offset:0 atIndex:2]; [en setBuffer:gbuf[idx] offset:0 atIndex:3]; [en setBytes:&R length:sizeof R atIndex:4];
        [en dispatchThreads:MTLSizeMake(n, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
        [en setComputePipelineState:grle[3]]; [en setBuffer:gbuf[idx] offset:0 atIndex:0]; [en setBuffer:g_tot offset:0 atIndex:1]; [en setBytes:&R length:sizeof R atIndex:2];
        [en dispatchThreads:MTLSizeMake(((size_t)W * H * 3 + 7) / 8, 1, 1) threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
        [en endEncoding]; [cb commit]; [cb waitUntilCompleted];
        CFRelease(ct);
        if (cb.error) return 0;
        return (((uint32_t *)g_tot.contents)[0] * 3 + 7) / 8 * 8;
    }
}

// Compressed frames with the per-frame byte budget (unit 2 = the 15-bit format, 3 = compressed 24-bit), all on the GPU, into
// gbuf[idx]. Returns the stream length in bytes, 0 if it failed.
static unsigned gpu_encode_rows(CVPixelBufferRef pb, int idx, unsigned unit) {
    @autoreleasepool {
        CVMetalTextureRef ct = NULL;
        if (CVMetalTextureCacheCreateTextureFromImage(NULL, gtc, pb, NULL, MTLPixelFormatBGRA8Unorm, W, H, 0, &ct) || !ct) return 0;
        id<MTLTexture> tx = CVMetalTextureGetTexture(ct);
        struct { uint32_t w, h, pad0, pad1; uint32_t t[4]; uint32_t mask, pad2[3]; } P = { W, H, 0, 0, { tint_on ? tint_r : 256u, tint_on ? tint_g : 256u, tint_on ? tint_b : 256u, 0 }, (uint32_t)(unit == 2 ? row_dither : 0), {0, 0, 0} };
        uint32_t ch = (0xffu << tol_bits) & 0xff;
        struct { uint32_t w, h, S, per, nseg, M, unit, cap, share; } R = { W, H, RLE_ROW, 1, H, unit == 2 ? (uint32_t)match_mask[level] : (ch | ch << 8 | ch << 16), unit, row_cap, row_cap / H };
        id<MTLCommandBuffer> cb = [gq commandBuffer];
        id<MTLComputeCommandEncoder> en = [cb computeCommandEncoder];
        [en setComputePipelineState:grow[0]]; [en setTexture:tx atIndex:0]; [en setBuffer:g_sizes offset:0 atIndex:0]; [en setBytes:&P length:sizeof P atIndex:1]; [en setBytes:&R length:sizeof R atIndex:2];
        [en dispatchThreads:MTLSizeMake((size_t)H * 4, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
        [en setComputePipelineState:grow[1]]; [en setBuffer:g_sizes offset:0 atIndex:0]; [en setBuffer:g_lvl offset:0 atIndex:1]; [en setBytes:&R length:sizeof R atIndex:2];
        [en dispatchThreads:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
        [en setComputePipelineState:grow[2]]; [en setBuffer:g_scr offset:0 atIndex:0]; [en setBuffer:g_cnt offset:0 atIndex:1]; [en setBuffer:g_lvl offset:0 atIndex:2]; [en setBytes:&P length:sizeof P atIndex:3]; [en setBytes:&R length:sizeof R atIndex:4];
        [en dispatchThreads:MTLSizeMake(H, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
        [en setComputePipelineState:grle[1]]; [en setBuffer:g_cnt offset:0 atIndex:0]; [en setBuffer:g_off offset:0 atIndex:1]; [en setBuffer:g_tot offset:0 atIndex:2]; [en setBytes:&R length:sizeof R atIndex:3];
        [en dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1024, 1, 1)];
        [en setComputePipelineState:grle[2]]; [en setBuffer:g_scr offset:0 atIndex:0]; [en setBuffer:g_cnt offset:0 atIndex:1]; [en setBuffer:g_off offset:0 atIndex:2]; [en setBuffer:gbuf[idx] offset:0 atIndex:3]; [en setBytes:&R length:sizeof R atIndex:4];
        [en dispatchThreads:MTLSizeMake(H, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
        [en setComputePipelineState:grle[3]]; [en setBuffer:gbuf[idx] offset:0 atIndex:0]; [en setBuffer:g_tot offset:0 atIndex:1]; [en setBytes:&R length:sizeof R atIndex:2];
        [en dispatchThreads:MTLSizeMake(((size_t)W * H * unit + 7) / 8, 1, 1) threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
        [en endEncoding]; [cb commit]; [cb waitUntilCompleted];
        CFRelease(ct);
        if (cb.error) return 0;
        unsigned size = (((uint32_t *)g_tot.contents)[0] * unit + 7) / 8 * 8;
        if (unit == 2 && size > size_high && level < 3) level++;                      // as encode(): the next frames get a coarser or finer match
        else if (unit == 2 && size < size_low && level > 0) level--;
        return size;
    }
}

static void emit_frame(CVPixelBufferRef pb);
static SCStream *stream;                                    // the running capture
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
    if (fb_possible) { CVPixelBufferRetain(pb); CVPixelBufferRelease(last_pb); last_pb = pb; }
    emit_frame(pb);
}
- (void)stream:(SCStream *)st didStopWithError:(NSError *)e {
    printf("capture stopped: %s\n", e.localizedDescription.UTF8String); fflush(stdout);
    if (st == stream) cap_dead = 1;                           // not for an earlier attempt that start-up has already replaced
}
@end
// Convert or compress a captured picture into a free buffer and make it the next one sent. Capture queue only.
static int gpu_fails;
static void emit_frame(CVPixelBufferRef pb) {
    int idx = -1;
    pthread_mutex_lock(&mu);
    for (int i = 0; i < NBUF; i++) if (i != latest && users[i] == 0) { idx = i; break; }
    pthread_mutex_unlock(&mu);
    if (idx < 0) return;
    uint64_t g0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    unsigned len = comp24 ? (row_cap ? gpu_encode_rows(pb, idx, 3) : gpu_encode24(pb, idx)) : compressed ? gpu_encode_rows(pb, idx, 2) : gpu_convert(pb, idx) ? frame_bytes : 0;
    if (!len) {                                             // skip the frame; the last one stays on screen. A run of failures restarts the stream.
        if (!gpu_fails++) { printf("GPU failed on a frame\n"); fflush(stdout); }
        if (gpu_fails > 120) cap_dead = 1;
        return;
    }
    gpu_fails = 0;
    buflen[idx] = len; last_size = len;
    uint64_t dt = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - g0; enc_ns += dt; enc_n++; if (dt > enc_max) enc_max = dt;
    buf_t[idx] = clock_gettime_nsec_np(CLOCK_UPTIME_RAW); buf_sent[idx] = 0;
    pthread_mutex_lock(&mu); latest = idx; pthread_mutex_unlock(&mu);
}

// ---------------- test mode: replay made-up desktop pictures, no virtual display or capture ----------------
#define REPLAY_N 90

// ---------------- stall watchdog state (fl_tick) ----------------
#define STUCK_TICKS 80              // 250 ms ticks without a frame before a full restart is asked for: 20 s
// A stream that has not completed one frame since it started is restarted after 5 s: by then fl_start() has been
// sending for some seconds and several stream restarts have failed, and a frame takes well under a second on any link.
// Only twice in a row; after that the 20 s apply, so that an adapter that is just slow to start is not restarted for ever.
#define DEAD_START_TICKS 20
#define DEAD_START_TRIES 2
static unsigned long tk_last;
static int tk_stalled, tk_attempts;
static int dead_starts;                  // streams in a row that were given up without one frame (kept across starts)
static void tick_reset(void) { tk_last = 0; stall_counted = 0; tk_stalled = tk_attempts = 0; }
static int stuck_limit(unsigned long done, int tries) { return !done && tries < DEAD_START_TRIES ? DEAD_START_TICKS : STUCK_TICKS; }

// ---------------- diagnostics for the dead start (#90): logging only ----------------
static uint64_t diag_t0;                       // when this start began
static const char *diag_last = "none";         // the last start step reached
static unsigned diag_ms(void) { return diag_t0 ? (unsigned)((clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - diag_t0) / 1000000) : 0; }
static void diag_step(const char *name) { diag_last = name; printf("diag: +%u ms %s (%lu frames sent)\n", diag_ms(), name, frames_done); }
// Reads of its own: a failure is printed and does not set io_err, so it changes nothing else. Reading 0x8000 clears
// its report bits, so this is only called where nothing waits on them.
static void diag_state(const char *when) {
    static const uint16_t regs[] = { 0x8000, R_PXCLK, R_PLL, R_RST, R_CTRL3, R_USB_LPM, R_USB_CTRL };
    char line[256]; int n = 0;
    for (unsigned i = 0; i < sizeof regs / sizeof *regs; i++) {
        unsigned char b[4];
        int r = libusb_control_transfer(h, 0xC0, 0x40, 0, regs[i], b, 4, 200);
        if (r == 4) n += snprintf(line + n, sizeof line - n, " %04x=%08x", regs[i], b[0] | b[1] << 8 | b[2] << 16 | (uint32_t)b[3] << 24);
        else n += snprintf(line + n, sizeof line - n, " %04x=failed(%d)", regs[i], r);
        if (r == LIBUSB_ERROR_NO_DEVICE) break;
    }
    printf("diag: +%u ms registers %s:%s\n", diag_ms(), when, line);
    if (has_bridge && !io_err) {               // does the HDMI chip still answer, and does it see the monitor?
        uint8_t v = it_rd(0x0E);
        if (io_err) printf("diag: +%u ms HDMI chip %s: no answer\n", diag_ms(), when);
        else printf("diag: +%u ms HDMI chip %s: status 0x0E=%02x\n", diag_ms(), when, v);
        io_err = 0;
    }
    fflush(stdout);
}

static int dead_at_link_check(unsigned long done, int tries) { return !done && tries < DEAD_START_TRIES; }
static int usb_failed;                         // this start's failure, kept after stop() has cleared io_err
int fl_usb_failed(void) { return usb_failed || io_err || dev_gone; }

// ---------------- session state ----------------
static CGVirtualDisplay *vdisplay;
static NSString *vdisplay_desc;                             // what it was created with: a kept display is reused only if this is unchanged
static SCStreamConfiguration *scfg;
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
    int found = 0, bus = 0, addr = 0;
    for (ssize_t i = 0; i < n; i++) {
        struct libusb_device_descriptor d;
        if (!libusb_get_device_descriptor(list[i], &d) && d.idVendor == 0x1d5c && d.idProduct == 0x2000) { found = 1; link_speed = libusb_get_device_speed(list[i]); bus = libusb_get_bus_number(list[i]); addr = libusb_get_device_address(list[i]); }
    }
    if (n >= 0) libusb_free_device_list(list, 1);
    int at = found ? bus << 8 | addr : 0;
    if (n >= 0 && at != usb_at) {
        if (found) printf("diag: adapter on USB at bus %d address %d\n", bus, addr);
        else if (usb_at > 0) printf("diag: adapter no longer on USB\n");
        usb_at = at;
    }
    return found;
}

int fl_monitor_present(void) {
    static libusb_context *probe;
    if (!probe && libusb_init(&probe)) return 0;
    libusb_device_handle *d = libusb_open_device_with_vid_pid(probe, 0x1d5c, 0x2000);
    if (!d) return 0;
    unsigned char b[4] = {0};
    int r = libusb_control_transfer(d, 0xC0, 0x40, 0, 0x8000, b, 4, 1000);
    libusb_close(d);
    return r == 4 && (b[0] & 1);
}

void fl_drop_display(void) { if (vdisplay) on_main(^{ vdisplay = nil; }); }

static void stop(int keep_display) {
    if (st_stream || st_slots) printf("diag: stopping +%u ms after the start began; last step: %s; %lu frames sent%s\n",
                                      diag_ms(), diag_last, frames_done, dev_gone ? "; adapter gone" : io_err ? "; register access failed" : "");
    if (st_stream) {
        dispatch_semaphore_t s = dispatch_semaphore_create(0);
        [stream stopCaptureWithCompletionHandler:^(NSError *e) { dispatch_semaphore_signal(s); }];
        wait_sem(s, 3);
        stream = nil; cap = nil; st_stream = 0;
    }
    running = 0;
    if (st_watchdog) { pthread_join(wd_thread, NULL); st_watchdog = 0; }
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
    load_set(SET_FULL);
    CVPixelBufferRelease(last_pb); last_pb = NULL;
    for (int k = SET_720; k < NSET; k++)
        for (int i = 0; i < NBUF; i++) { set_gbuf[k][i] = nil; free(set_bufs[k][i]); set_bufs[k][i] = NULL; }
    cur_out = OUT_FULL; fb_possible = 0;
    usb_failed |= io_err || dev_gone;
    if (st_h && !dev_gone) { io_err = 0; fl_upd(R_RST, 1u << 15, 1u << 15); }   // blank the output
    if (st_claimed) { libusb_release_interface(h, 0); st_claimed = 0; }
    if (st_h) { libusb_close(h); h = NULL; st_h = 0; }
    if (st_ctx) { libusb_exit(ctx); ctx = NULL; st_ctx = 0; }
    gpu_teardown();
    for (int i = 0; i < NBUF; i++) { free(bufs[i]); bufs[i] = NULL; }
    if (!keep_display) fl_drop_display();
    paused = 0;
}
void fl_stop(void) { stop(0); }
void fl_stop_keep_display(void) { stop(1); }

#define FAIL(...) do { snprintf(err, errlen, __VA_ARGS__); note_failed_start(err); fl_stop(); return -1; } while (0)

unsigned fl_frame_size(void) { return last_size; }

static void prog_timing(struct mode m, struct pll modepll) {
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
    fl_upd(R_ACLK, (1u << 29) | (1u << 27) | (1u << 28) | (1u << 24), (1u << 28) | (1u << 24));
    fl_upd(0x801C, 0x3FFF0000, 0);
    fl_upd(R_USB_LPM, 1u << 13, 1u << 13);
}
static void prog_bridge(struct mode m) {
    if (!has_bridge) return;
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
}

// Stop resubmitting and let the queued frames finish. Returns 0 if they did not within a second.
static int pause_stream(void) {
    paused = 1;
    for (int i = 0; i < 1000 && inflight > 0; i++) usleep(1000);
    return inflight <= 0;
}
static void resume_stream(void) {      // safe after a failed pause_stream() too: slots still in flight are skipped
    paused = 0;
    refill_slots();
}
static void load_set(int n) {
    if (n == cur_set) return;
    for (int i = 0; i < NBUF; i++) {
        set_bufs[cur_set][i] = bufs[i]; set_gbuf[cur_set][i] = gbuf[i];
        bufs[i] = set_bufs[n][i]; gbuf[i] = set_gbuf[n][i];
        set_bufs[n][i] = NULL; set_gbuf[n][i] = nil;
    }
    cur_set = n;
}
static double out_need(int o) { return (double)out_mode[o].hd * out_mode[o].vd * outs[o].bytes_per_pixel * outs[o].hz; }
// Which output to step down to, given the bytes a second the link has just shown. -1: nothing smaller to go to.
static int pick_output(double rate) {
    if (weak_give_up == FL_USE_COMPRESSION) {
        // Compressed frames vary in size, so the rate says little: take the next step each time, and 720p raw last.
        static const int ladder[] = { OUT_C60, OUT_C50, OUT_C40, OUT_C30, OUT_720 };
        int at = -1;
        for (int i = 0; i < 5; i++) if (ladder[i] == cur_out) at = i;
        for (int i = at + 1; i < 5; i++) if (out_ok[ladder[i]] && rate_allowed(outs[ladder[i]].hz, 1)) return ladder[i];
        return -1;
    }
    int want[4], n = 0;
    if (weak_give_up == FL_GIVE_UP_SPEED) {
        if (rate_allowed(50, weak_50)) want[n++] = OUT_50;
        if (rate_allowed(40, weak_40)) want[n++] = OUT_40;
        if (rate_allowed(30, 1)) want[n++] = OUT_30;
    }
    else if (weak_give_up == FL_GIVE_UP_COLOR) want[n++] = OUT_16;
    want[n++] = OUT_720;                                    // the safety net: needs the least of all
    int smallest = -1;
    for (int i = 0; i < n; i++) {
        int o = want[i];
        if (!out_ok[o] || out_need(o) >= out_need(cur_out)) continue;
        if (out_need(o) * WEAK_HEADROOM <= rate) return o;
        smallest = o;
    }
    return smallest;
}
// The chip's wire format only: the monitor keeps its signal, so nothing blinks.
static void prog_format(void) {
    fl_upd(R_PXCLK, (1u << 6) | (1u << 24), (bpp == 2 ? 1u << 6 : 0) | (compressed ? 1u << 24 : 0));
    fl_upd(R_PXCLK, 1u << 12, 1u << 12);                    // clear the line-buffer flags
}
static void emit_frame(CVPixelBufferRef pb);
// Nothing may be in flight or being converted: change the frame buffers to what output o needs.
static void use_output(int o) {
    load_set(outs[o].set);
    cur_out = o; out_hz = outs[o].hz; W = out_mode[o].hd; H = out_mode[o].vd;
    bpp = outs[o].bytes_per_pixel; dither = 1; frame_bytes = ((W * H * bpp) + 7) & ~7u; latest = 0;
    for (int i = 0; i < NBUF; i++) { memset(bufs[i], 0, frame_bytes); buflen[i] = frame_bytes; }
    if (outs[o].packed) {                                   // compressed frames go out at their own length
        compressed = comp24 = 1;
        for (int i = 0; i < NBUF; i++) buflen[i] = finish_stream24(bufs[i], put_run24_end(bufs[i], 0, 0, W * H));
    } else compressed = comp24 = 0;
    last_size = buflen[0];
    if (last_pb && CVPixelBufferGetWidth(last_pb) == W && CVPixelBufferGetHeight(last_pb) == H) emit_frame(last_pb);   // or a still screen stays black
    fastwd_ms = 3000 / out_hz > FASTWD_MIN_MS ? 3000 / out_hz : FASTWD_MIN_MS;
}
// While streaming. A change of size or refresh rate makes the monitor re-sync, so the screen goes blank for a moment.
static void fall_back(int o) {
    pthread_mutex_lock(&wd_mu);
    int resync = strcmp(outs[o].mode, outs[cur_out].mode) != 0;      // a different size or refresh rate
    __block int ok = 0;
    dispatch_sync(capq, ^{ ok = pause_stream(); if (ok) use_output(o); });
    if (ok) {
        if (resync) { prog_timing(out_mode[o], out_pll[o]); fl_upd(R_PXCLK, 1u << 12, 1u << 12); }
        else prog_format();
        if (buf_level < 1 && !depth_fixed) set_level(1);    // a weak link keeps at least three frames queued
    }
    resume_stream();
    if (ok) {
        if (resync) {
        usleep(300000);
        prog_bridge(out_mode[o]);
        if (audio_on) audio_setup(out_mode[o].name);
        scfg.width = W; scfg.height = H;
        [stream updateConfiguration:scfg completionHandler:^(NSError *e) { if (e) printf("could not resize the capture: %s\n", e.localizedDescription.UTF8String); }];
        }
        uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        settle_until = now + 3000000000ull; weak_from = now + WEAK_WARMUP_NS; t_last_done = now; fw_armed_at = frames_done + 30;
        printf("weak link: now sending %s\n", outs[o].label);
    } else printf("weak link: could not pause the stream; staying as it is\n");
    fflush(stdout);
    pthread_mutex_unlock(&wd_mu);
}
static void check_link(void) {
    uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    if (!fb_possible || now < weak_from || dev_gone || stream_stalled(now, t_last_done)) { chk_at = 0; chk_slow = 0; return; }
    int first = cur_out == OUT_FULL;
    // a stall restart or a failed transfer (an unplug) is not a slow link: start over
    if (chk_at && (stall_events != chk_stalls || stream_errors != chk_errors)) { chk_at = 0; chk_slow = 0; }
    if (chk_at) {
        // weak_gaps % WEAK_FIRST_GAPS is the oldest of the latest few
        uint64_t oldest = weak_gap_at[weak_gaps % WEAK_FIRST_GAPS];
        int gaps = first && weak_gaps >= WEAK_FIRST_GAPS && oldest > weak_from && now - oldest < WEAK_GAP_NS;
        if (!gaps && now - chk_at < 1000000000ull) return;
        double fps = (frames_done - chk_frames) * 1e9 / (now - chk_at);
        chk_slow = fps < out_hz * (first ? WEAK_FIRST_FRACTION : WEAK_RUN_FRACTION) ? chk_slow + 1 : 0;
        if (gaps || chk_slow >= (first ? 1 : 2)) {
            // after gaps the window may be too short to measure, so assume the link is just short of the full rate
            double most = out_hz * WEAK_FIRST_FRACTION;
            int o = pick_output((gaps && (now - chk_at < 500000000ull || fps > most) ? most : fps) * frame_bytes);
            if (o >= 0) { printf("weak link: %s, %.0f of %u frames a second\n", gaps ? "gaps" : "slow", fps, out_hz); fall_back(o); }
            chk_slow = 0;
        }
    }
    chk_at = now; chk_frames = frames_done; chk_stalls = stall_events; chk_errors = stream_errors;
}

// The black frames sent until the first capture, for a USB 2 link. A plain black frame compresses to a few bytes, and
// the chip stalls when real frames of hundreds of KB suddenly follow, so these are written in short runs to be about as
// big as a real one.
#define USB2_START_BYTES 500000u
static unsigned black_stream(uint8_t *o) {
    unsigned total = W * H, unit = comp24 ? 6 : 4;          // bytes for one literal and its repeat count
    unsigned run = (total * unit + USB2_START_BYTES - 1) / USB2_START_BYTES, p = 0, n = 0;
    if (run < 2) run = 2;
    for (; p + run < total; p += run) n = comp24 ? put_run24(o, n, 0, run) : put_run((uint16_t *)o, n, 0, run);
    return comp24 ? finish_stream24(o, put_run24_end(o, n, 0, total - p))
                  : finish_stream((uint16_t *)o, put_run_end((uint16_t *)o, n, 0, total - p));
}

// Is macOS showing this display at exactly this size and rate?
static int display_mode_is(CGDirectDisplayID d, unsigned w, unsigned h, unsigned hz) {
    CGDisplayModeRef dm = CGDisplayCopyDisplayMode(d);
    if (!dm) { printf("kept display: macOS reports no current mode\n"); return 0; }
    int is = CGDisplayModeGetWidth(dm) == w && CGDisplayModeGetHeight(dm) == h &&
             CGDisplayModeGetPixelWidth(dm) == w && CGDisplayModeGetPixelHeight(dm) == h && fabs(CGDisplayModeGetRefreshRate(dm) - hz) < 1;
    if (!is) printf("kept display: macOS shows %zux%zu (%zux%zu pixels) at %g Hz, wanted %ux%u at %u Hz\n", CGDisplayModeGetWidth(dm), CGDisplayModeGetHeight(dm),
                    CGDisplayModeGetPixelWidth(dm), CGDisplayModeGetPixelHeight(dm), CGDisplayModeGetRefreshRate(dm), w, h, hz);
    CGDisplayModeRelease(dm);
    return is;
}

int fl_start(const char *want, enum fl_format format, char *err, size_t errlen) {
    diag_t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW); diag_last = "none";
    drive_log(0, "adapter set-up begins");
    fl_present();                                           // reads the link speed
    usb2 = link_speed > 0 && link_speed < LIBUSB_SPEED_SUPER;
    if (!strcmp(want, "auto")) want = usb2 ? "720p" : "1080p";   // USB 2.0 links: 720p60 is the default

    if (format == FL_AUTO) {
        format = link_speed >= LIBUSB_SPEED_SUPER ? FL_RGB888 : FL_COMPRESSED;
        printf("link speed %s: using %s\n", link_speed >= LIBUSB_SPEED_SUPER ? "USB 3" : "USB 2 or unknown", format == FL_RGB888 ? "24-bit raw" : "compressed");
    }
    io_err = 0; usb_failed = 0; dev_gone = 0; cap_dead = 0; running = 0; paused = 0; inflight = 0;
    frames_done = stream_errors = captured = 0; stall_events = 0; latest = 0; tint_poll = 0;
    tick_reset();
    memset(users, 0, sizeof users); memset(buf_t, 0, sizeof buf_t); memset(buf_sent, 0, sizeof buf_sent);
    comp24 = format == FL_COMPRESSED24;
    compressed = format == FL_COMPRESSED || comp24;
    fastwd_ms = FASTWD_MIN_MS;                        // raised below for slow refresh rates
    t_last_done = 0; fw_restart_at = 0;
    fw_armed_at = ~0ul;                               // armed once set-up is finished
    nslots = SLOTS; buf_level = buf_mode == 2 ? 0 : buf_mode ? 4 : 2; active_slots = depth_fixed ? depth_fixed : (int)frames_for_level(buf_level); late_events = 0; settle_until = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + 20000000000ull; tint_on = 0; weak_from = ~0ull; weak_gaps = 0;
    size_high = usb2 ? 560000u : 2000000u; size_low = usb2 ? 448000u : 900000u;   // a USB 2 link carries about 576 KB per frame at 60 Hz
    row_cap = usb2 ? 520000u : 0;
    if (depth_fixed) printf("fixed queue depth: %d frames in flight\n", depth_fixed);
    bpp = format == FL_RGB888 ? 3 : 2; dither = format == FL_RGB565_DITHER;
    level = 0;
    struct pll nominal; uint32_t c0 = 0;
    if (pll_calc(MIN_PIX * PREC, &nominal, &c0) >= PPM_MAX) FAIL("clock calculation failed");

    if (libusb_init(&ctx)) FAIL("libusb init failed");
    st_ctx = 1;
    libusb_set_option(ctx, LIBUSB_OPTION_LOG_LEVEL, LIBUSB_LOG_LEVEL_WARNING);   // names the macOS error (#96)
    h = libusb_open_device_with_vid_pid(ctx, 0x1d5c, 0x2000);
    if (!h) FAIL("adapter not found (plugged in?)");
    st_h = 1;
    if (libusb_claim_interface(h, 0) || libusb_set_interface_alt_setting(h, 0, 1)) FAIL("cannot claim the adapter (another copy running?)");
    st_claimed = 1;
    chip_n = chip_printed = 0; chip_total = 0;
    drive_checked = 0;

    fl_upd(R_RST, 1u << 15, 1u << 15); usleep(10000);
    set_pll(&nominal);
    fl_upd(R_I2C_SC, SC_DETECT_BITS, 0);
    fl_upd(R_I2C_SC, SC_DETECT_BITS, 1u << 30);
    usleep(750000);
    fl_upd(R_I2C_SC, SC_DETECT_BITS, SC_DETECT_BITS);
    fl_upd(R_CTRL3, 1u << 10, 0);
    fl_upd(R_USB_LPM, (1u << 19) | (1u << 20), (1u << 19) | (1u << 20));
    uint32_t id = 0;
    has_bridge = bridge_probe(&id);
    if (io_err) FAIL("USB register access failed");
    diag_step("adapter opened");
    if (!has_bridge) printf("no IT66121 on this adapter: using the VGA output (no HDMI audio set-up)\n");
    else if ((id & 0xffff) != 0x4954 || ((id >> 16) & 0xff) != 0x12) FAIL("the HDMI bridge is not an IT66121 (unsupported adapter)");
    read_edid();
    int edid_seen = edid.valid;
    if (ignore_edid && edid.valid) {                          // troubleshooting: act as if the monitor gave no EDID
        printf("monitor EDID ignored (ignoreEDID is on): built-in modes, saved refresh-rate setting\n");
        memset(&edid, 0, sizeof edid); memset(edid_raw, 0, sizeof edid_raw);
    }
    // Status bit 0 is the chip's "monitor connected". A monitor that answers with its identity counts too, in case the bit lies.
    if (!edid.valid && !edid_seen && !(fl_rd(0x8000) & 1) && !io_err) { snprintf(err, errlen, "no monitor on the adapter's HDMI port"); fl_stop(); return FL_NO_MONITOR; }
    diag_step("monitor identity read");
    build_modes();
    struct mode m = {0};
    for (unsigned i = 0; i < sizeof modes / sizeof *modes; i++) if (!strcmp(modes[i].name, want)) m = modes[i];
    for (int i = 0; i < navail && !m.name; i++) if (!strcmp(avail[i].name, want)) m = avail[i];
    if (!m.name) {                                            // a saved choice this monitor does not list
        printf("mode %s is not available on this monitor; using 1080p\n", want);
        for (unsigned i = 0; i < sizeof modes / sizeof *modes; i++) if (!strcmp(modes[i].name, "1080p")) m = modes[i];
    }
    if (usb2 && m.hd * m.vd > USB2_MAX_PIXELS) {            // the saved choice stays: it applies again on a USB 3 port
        printf("USB 2 link: %s does not fit, using 720p\n", m.name);
        last_resort_mode(&m);
    }
    cur_mode = m.name; cur_hz = mode_hz(&m);
    desk_w = m.hd; desk_h = m.vd; cur_out = OUT_FULL; out_hz = cur_hz; cur_set = SET_FULL; fb_possible = 0; chk_at = 0; chk_slow = 0;
    if (cur_hz && 3000 / cur_hz > fastwd_ms) fastwd_ms = 3000 / cur_hz;     // never less than three frame periods
    W = m.hd; H = m.vd; frame_bytes = ((W * H * bpp) + 7) & ~7u;

    struct pll modepll;
    if (mode_calc(&m, &modepll)) FAIL("cannot reach the %s pixel clock", want);
    for (int i = 0; i < NBUF; i++) {                      // start with black frames
        { size_t bl = ((size_t)W * H * 3 + 16 + 16383) & ~(size_t)16383; if (posix_memalign((void **)&bufs[i], 16384, bl)) FAIL("out of memory"); memset(bufs[i], 0, bl); }
        buflen[i] = usb2 && compressed ? black_stream(bufs[i])
                  : comp24 ? finish_stream24(bufs[i], put_run24_end(bufs[i], 0, 0, W * H))
                  : compressed ? finish_stream((uint16_t *)bufs[i], put_run_end((uint16_t *)bufs[i], 0, 0, W * H)) : frame_bytes;
    }
    last_size = buflen[0];
    // what to fall back to, and the extra frame buffers, in case the link turns out to be too slow for 1080p60
    fb_possible = format == FL_RGB888 && !usb2 && !strcmp(m.name, "1080p") && cur_hz == 60;
    for (int o = 0; o < NOUT; o++) {
        out_ok[o] = 0;
        for (unsigned i = 0; i < sizeof modes / sizeof *modes; i++) if (!strcmp(modes[i].name, outs[o].mode)) out_mode[o] = modes[i];
        int have = o == OUT_720 ? last_resort_mode(&out_mode[o]) : 1;
        mode_quiet = 1; out_ok[o] = have && !mode_calc(&out_mode[o], &out_pll[o]); mode_quiet = 0;
    }
    if (!out_ok[OUT_720]) fb_possible = 0;
    if (fb_possible) {
        static const unsigned fb_hz[] = { 50, 40, 30 };
        printf("fallback refresh rates:");
        for (int i = 0; i < 3; i++) { int t = monitor_takes(fb_hz[i]); printf(" %u Hz %s;", fb_hz[i], t < 0 ? (fb_hz[i] == 30 || (fb_hz[i] == 50 ? weak_50 : weak_40) ? "allowed (no EDID)" : "off (no EDID)") : t ? "monitor takes it" : "monitor does not list it"); }
        printf("\n");
    }
    for (int k = SET_720; fb_possible && k < NSET; k++) {
        if (k == SET_16 && weak_give_up != FL_GIVE_UP_COLOR) continue;
        int o = k == SET_720 ? OUT_720 : OUT_16;
        size_t len = (size_t)out_mode[o].hd * out_mode[o].vd * outs[o].bytes_per_pixel;
        for (int i = 0; i < NBUF; i++) {
            if (posix_memalign((void **)&set_bufs[k][i], 16384, (len + 16 + 16383) & ~(size_t)16383)) { set_bufs[k][i] = NULL; fb_possible = 0; break; }
            memset(set_bufs[k][i], 0, len);
        }
    }
    if (weak_give_up != FL_GIVE_UP_COLOR) out_ok[OUT_16] = 0;
    if (!gpu_setup()) FAIL("a working GPU (Metal) is needed");
    gpu_on = 1;
    printf("GPU conversion on (%s)\n", comp24 ? "compressed 24-bit" : compressed ? "compressed 15-bit" : bpp == 3 ? "24-bit" : dither ? "16-bit dithered" : "16-bit");
    fflush(stdout);
    for (int k = SET_720; gpu_on && fb_possible && k < NSET; k++) {
        if (!set_bufs[k][0]) continue;
        int o = k == SET_720 ? OUT_720 : OUT_16;
        size_t len = ((size_t)out_mode[o].hd * out_mode[o].vd * outs[o].bytes_per_pixel + 16383) & ~(size_t)16383;
        for (int i = 0; i < NBUF; i++) {
            set_gbuf[k][i] = [gdev newBufferWithBytesNoCopy:set_bufs[k][i] length:len options:MTLResourceStorageModeShared deallocator:nil];
            if (!set_gbuf[k][i]) fb_possible = 0;
        }
    }

    prog_timing(m, modepll);
    if (io_err) FAIL("USB register access failed");

    libusb_clear_halt(h, EP_OUT);
    for (int i = 0; i < nslots; i++) {
        for (int k = 0; k < MAXCH; k++) slots[i].frame[k] = libusb_alloc_transfer(0);
        slots[i].zlp = libusb_alloc_transfer(0);
        slots[i].busy = 0;
        libusb_fill_bulk_transfer(slots[i].zlp, h, EP_OUT, (unsigned char *)"", 0, zlp_cb, &slots[i], 10000);
    }
    st_slots = 1;
    running = 1;
    chip_events_start();
    raise_libusb_thread();
    if (pthread_create(&events_thread, NULL, events, NULL)) FAIL("cannot start the USB thread");
    if (pthread_create(&wd_thread, NULL, fast_watchdog, NULL)) FAIL("cannot start the fast watchdog");
    st_watchdog = 1; printf("fast watchdog: restart after %u ms without a frame\n", fastwd_ms);
    st_thread = 1;
    for (int i = 0; i < nslots; i++) {
        slots[i].parked = i >= active_slots;
        if (slots[i].parked) continue;
        submit_pair(&slots[i]);
    }
    diag_step("streaming started");
    usleep(300000);
    if (fb_possible) {                              // before the monitor is switched on, so a fallback here is not seen
        unsigned long f0 = frames_done; uint64_t p0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        usleep(1000000);
        uint64_t p1 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        double fps = (frames_done - f0) * 1e9 / (p1 - p0);
        int stuck = stream_stalled(p1, t_last_done);
        printf("link check: %.0f frames a second at 1080p%s\n", fps, stuck ? " (the stream is stalled: not a measure of the link)" : "");
        if (dead_at_link_check(frames_done, dead_starts)) {       // don't finish setting up a stream that is already dead
            dead_starts++;
            printf("  no frame since the stream started: starting again\n");
            diag_state("giving up on a dead start at the link check");
            snprintf(err, errlen, "the adapter took no picture data");
            fl_stop();
            return FL_DEAD_START;
        }
        int o = !stuck && fps < WEAK_START_FPS ? pick_output(fps * frame_bytes) : -1;
        if (o >= 0 && pause_stream()) {
            use_output(o);
            prog_timing(out_mode[o], out_pll[o]);
            fl_upd(R_PXCLK, 1u << 12, 1u << 12);
            m = out_mode[o];
            if (buf_level < 1 && !depth_fixed) { buf_level = 1; active_slots = (int)frames_for_level(1); }
            printf("weak link: sending %s\n", outs[o].label);
        }
        if (paused) { resume_stream(); usleep(300000); }
    }

    diag_step("link check done");
    diag_state("at the link check");
    prog_bridge(m);
    if (audio_on && has_bridge) { audio_setup(m.name); usleep(1500000); audio_report(); }
    if (io_err) FAIL("USB register access failed (bridge setup)");
    diag_step("HDMI and audio set up");
    printf("adapter up: %ux%u (%s)\n", W, H, comp24 ? "compressed 24-bit" : compressed ? "compressed" : bpp == 2 ? (dither ? "RGB565, dithered" : "RGB565") : "RGB888");


    // virtual display + capture
    static unsigned bad_ident[3]; static int bad_ident_set = 0;     // a monitor identity macOS refused to offer for capture (some TVs)
    int generic_ident = bad_ident_set && bad_ident[0] == edid.vendor && bad_ident[1] == edid.product && bad_ident[2] == edid.serial;
retry_virtual_display:;
    __block CGVirtualDisplay *vd = nil;
    __block BOOL vok = NO, reused = NO, stale = NO;
    unsigned vw = desk_w, vh = desk_h;             // macOS keeps this size even when less is sent
    on_main(^{
        CGVirtualDisplayDescriptor *d = [[CGVirtualDisplayDescriptor alloc] init];
        d.name = edid.valid && edid.name[0] ? [NSString stringWithUTF8String:edid.name] : @"USB display (FL2000)";
        d.maxPixelsWide = 1920; d.maxPixelsHigh = 1080;
        d.sizeInMillimeters = edid.mm_w ? CGSizeMake(edid.mm_w, edid.mm_h) : CGSizeMake(509, 286);
        BOOL real_ident = edid.valid && !generic_ident;       // the monitor's own vendor/product/serial (color profiles key on them)
        d.vendorID = real_ident ? edid.vendor : 0x1d5c; d.productID = real_ident ? edid.product : 0x2000; d.serialNum = real_ident ? edid.serial : 1;
        if (edid.valid && [d respondsToSelector:@selector(setRedPrimary:)]) {
            d.redPrimary = CGPointMake(edid.prim[0], edid.prim[1]); d.greenPrimary = CGPointMake(edid.prim[2], edid.prim[3]);
            d.bluePrimary = CGPointMake(edid.prim[4], edid.prim[5]); d.whitePoint = CGPointMake(edid.prim[6], edid.prim[7]);
        }
        d.queue = dispatch_get_main_queue();
        CGVirtualDisplaySettings *vs = [[CGVirtualDisplaySettings alloc] init];
        vs.hiDPI = 0;
        NSMutableArray *ml = [NSMutableArray arrayWithObject:[[CGVirtualDisplayMode alloc] initWithWidth:vw height:vh refreshRate:cur_hz]];
        NSMutableArray *sizes = [NSMutableArray arrayWithObject:[NSString stringWithFormat:@"%ux%u@%u", vw, vh, cur_hz]];
        for (int k = 0; k < navail; k++)                                      // the others, chosen in macOS Displays settings
            if (avail[k].hd != vw || avail[k].vd != vh || mode_hz(&avail[k]) != cur_hz) {
                [ml addObject:[[CGVirtualDisplayMode alloc] initWithWidth:avail[k].hd height:avail[k].vd refreshRate:mode_hz(&avail[k])]];
                [sizes addObject:[NSString stringWithFormat:@"%ux%u@%u", avail[k].hd, avail[k].vd, mode_hz(&avail[k])]];
            }
        NSMutableString *desc = [NSMutableString stringWithFormat:@"%@ %u %u %u, monitor %u %u %u, %u %u mm, colors", d.name, d.vendorID, d.productID, d.serialNum,
                                 edid.vendor, edid.product, edid.serial, edid.mm_w, edid.mm_h];
        for (int k = 0; k < 8; k++) [desc appendFormat:@" %g", edid.prim[k]];
        [sizes sortUsingSelector:@selector(compare:)];                      // the same modes in another order are the same display
        [desc appendFormat:@", %@", [sizes componentsJoinedByString:@" "]];
        if (vdisplay) {                                       // kept over a restart (fl_stop_keep_display)
            BOOL same = [desc isEqualToString:vdisplay_desc];
            if (!same) printf("kept display: its description changed\n  was: %s\n  now: %s\n", vdisplay_desc.UTF8String, desc.UTF8String);
            if (same && display_mode_is(vdisplay.displayID, vw, vh, cur_hz)) { vd = vdisplay; vok = reused = YES; }
            else { vdisplay = nil; stale = YES; }
            return;
        }
        vd = [[CGVirtualDisplay alloc] initWithDescriptor:d];
        vs.modes = ml;
        vok = vd && [vd applySettings:vs];
        vdisplay = vd; vdisplay_desc = desc;
    });
    if (stale) {
        printf("not reusing the kept virtual display; creating a new one\n"); fflush(stdout);
        usleep(1500000);
        goto retry_virtual_display;
    }
    if (!vok) FAIL("could not create the virtual display (the private API may have changed)");
    if (reused) { printf("keeping the virtual display\n"); fflush(stdout); }
    else usleep(2000000);

    // macOS remembers the last resolution used on "this monitor" and offers scaled modes, so a
    // 1080p session could silently come up at 720p and be stretched. Force the matching mode.
    if (!reused) on_main(^{                        // a kept display is already in the right mode (checked above)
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
    if (!reused) usleep(500000);

    __block SCDisplay *target = nil; __block NSError *serr = nil;
    unsigned vid = vd.displayID;
    // macOS can take a while to offer a new display, and the Screen Recording / display-choice popup may be on screen:
    // ask again for up to 30 s before giving up.
    for (int attempt = 0; attempt < 30; attempt++) {
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        [SCShareableContent getShareableContentWithCompletionHandler:^(SCShareableContent *c, NSError *e) {
            serr = e;
            for (SCDisplay *dd in c.displays) if (dd.displayID == vid) target = dd;
            dispatch_semaphore_signal(sem);
        }];
        if (wait_sem(sem, 10)) FAIL("timed out asking macOS for the displays (Screen Recording permission?)");
        if (target || serr) break;
        if (attempt == 0) { printf("waiting for macOS to offer the virtual display (if a display choice pops up, pick Extend Display)\n"); fflush(stdout); }
        usleep(1000000);
    }
    if (!serr && !target && reused) {              // a new display first, before blaming the monitor's identity
        printf("macOS did not offer the kept virtual display; creating a new one\n"); fflush(stdout);
        on_main(^{ vdisplay = nil; vd = nil; });
        usleep(1500000);
        goto retry_virtual_display;
    }
    if (!serr && !target && edid.valid && !generic_ident) {
        printf("macOS did not offer the virtual display under this monitor's own vendor/product/serial; retrying with a generic one\n"); fflush(stdout);
        bad_ident[0] = edid.vendor; bad_ident[1] = edid.product; bad_ident[2] = edid.serial; bad_ident_set = 1; generic_ident = 1;
        on_main(^{ vdisplay = nil; vd = nil; });
        usleep(1500000);
        goto retry_virtual_display;
    }
    if (serr || !target) FAIL("cannot capture the virtual display: %s. Allow Screen Recording in System Settings > Privacy & Security",
                              serr ? serr.localizedDescription.UTF8String : "not offered");
    // Right after a login or reboot macOS may offer the display but not yet be ready to capture it (the start never completes,
    // or fails with "Failed to find any displays"). Try again a few times, looking the display up afresh, before giving up.
    for (int attempt = 0; ; attempt++) {
        SCContentFilter *f = [[SCContentFilter alloc] initWithDisplay:target excludingWindows:@[]];
        SCStreamConfiguration *cfg = [[SCStreamConfiguration alloc] init];
        cfg.width = W; cfg.height = H; cfg.scalesToFit = YES; cfg.pixelFormat = kCVPixelFormatType_32BGRA; cfg.colorSpaceName = kCGColorSpaceSRGB;
        cfg.minimumFrameInterval = CMTimeMake(1, 60); cfg.queueDepth = capture_depth_for_level(buf_level) + fb_possible; cfg.showsCursor = YES; scfg = cfg;
        cap = [[Cap alloc] init];
        stream = [[SCStream alloc] initWithFilter:f configuration:cfg delegate:cap];
        NSError *e2 = nil;
        // Must be a SERIAL queue: on a concurrent one, two frames arriving together during animation
        // could be written into the same buffer while it is being sent.
        if (!capq) capq = dispatch_queue_create("fl2000.capture", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
        [stream addStreamOutput:cap type:SCStreamOutputTypeScreen sampleHandlerQueue:capq error:&e2];
        if (e2) FAIL("capture setup failed: %s", e2.localizedDescription.UTF8String);
        __block NSError *se = nil; dispatch_semaphore_t s2 = dispatch_semaphore_create(0);
        [stream startCaptureWithCompletionHandler:^(NSError *e) { se = e; dispatch_semaphore_signal(s2); }];
        int timed_out = wait_sem(s2, 10);
        if (!timed_out && !se) break;
        if (attempt >= 2) {
            if (timed_out) FAIL("capture did not start");
            FAIL("capture start failed: %s", se.localizedDescription.UTF8String);
        }
        printf("capture did not start (%s); trying again\n", timed_out ? "no answer in 10 s" : se.localizedDescription.UTF8String); fflush(stdout);
        [stream stopCaptureWithCompletionHandler:^(NSError *e) { (void)e; }];
        stream = nil; cap = nil;
        usleep(3000000);
        dispatch_semaphore_t sem2 = dispatch_semaphore_create(0); __block SCDisplay *fresh = nil;
        [SCShareableContent getShareableContentWithCompletionHandler:^(SCShareableContent *c, NSError *e) {
            (void)e; for (SCDisplay *dd in c.displays) if (dd.displayID == vid) fresh = dd;
            dispatch_semaphore_signal(sem2);
        }];
        if (!wait_sem(sem2, 10) && fresh) target = fresh;
    }
    st_stream = 1;
    settle_until = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + 8000000000ull;
    weak_from = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + WEAK_WARMUP_NS;
    adapt_seen = 0; adapt_calm = clock_gettime_nsec_np(CLOCK_UPTIME_RAW); reset_late_counts();
    fw_armed_at = frames_done;                       // set-up is done: a stream that is already stuck restarts at once
    printf("virtual display %u is live\n", vid); fflush(stdout);
    diag_step("set-up complete");
    note_good_start();
    diag_state("after set-up");
    // Reading the status acknowledges the chip's reports, so that the next change sends a new one.
    mon_reports = chip_total; mon_seen = fl_rd(0x8000) & 1;
    return 0;
}

// ---------------- watchdog ----------------
// Night Shift is not applied through the gamma tables, so ask CoreBrightness. Returns per-channel gains (1 = no tint).
typedef struct { int hour, minute; } NSTime;
typedef struct { char active, enabled, sunSchedulePermitted; int mode; NSTime from, to; unsigned long long disableFlags; char available; } NSStatus;
// The color matrix macOS itself applies to the real screens (linear light). Its row sums are what white
// becomes. 0 if this macOS does not offer it, and the caller then works the tint out from the temperature.
static int color_ramp_gains(float g[3]) {
    static id sys; static int tried;
    if (!tried) {
        tried = 1;
        Class c = NSClassFromString(@"BrightnessSystemClient");
        if (c) sys = [[c alloc] init];
    }
    if (![sys respondsToSelector:NSSelectorFromString(@"copyPropertyForKey:")]) return 0;
    id ramp = CFBridgingRelease(((CFTypeRef (*)(id, SEL, id))objc_msgSend)(sys, NSSelectorFromString(@"copyPropertyForKey:"), @"ColorRamp"));
    id m = [ramp isKindOfClass:NSDictionary.class] ? [(NSDictionary *)ramp objectForKey:@"ColorRampTarget"] : nil;
    if (![m isKindOfClass:NSArray.class] || [(NSArray *)m count] != 9) return 0;
    for (int k = 0; k < 3; k++) {
        float v = 0;
        for (int j = 0; j < 3; j++) v += [[(NSArray *)m objectAtIndex:k * 3 + j] floatValue];
        if (!(v > 0.05f && v < 1.5f)) return 0;
        v = fminf(1.f, v);
        g[k] = v <= 0.0031308f ? 12.92f * v : 1.055f * powf(v, 1 / 2.4f) - 0.055f;   // to sRGB, as the pixels are
    }
    return 1;
}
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
    if (color_ramp_gains(g)) return;
    float cct = 2700;                                           // already follows the strength slider
    ((BOOL (*)(id, SEL, float *))objc_msgSend)(client, NSSelectorFromString(@"getCCT:"), &cct);
    if (cct < 1000 || cct > 6500) return;
    float t = cct / 100.f;                                      // black-body approximation, relative to a 6500 K white
    float r = 1.0f, gg = fminf(1.f, fmaxf(0.f, (99.4708f * logf(t) - 161.1196f) / 255.f)), bb = t >= 66 ? 1.f : fminf(1.f, fmaxf(0.f, (138.5177f * logf(t - 10) - 305.0448f) / 255.f));
    g[0] = r; g[1] = gg; g[2] = bb;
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
    if (tinted != tint_on) { printf("color tint %s (R %.2f G %.2f B %.2f)\n", tinted ? "on" : "off", gain[0], gain[1], gain[2]); fflush(stdout); }
    tint_on = tinted;
}

// Adaptive buffering: a late frame is a visible flash, so deepen the queue at once and relax after 90 quiet seconds.
static void set_level(int n) {
    buf_level = n; active_slots = (int)frames_for_level(n);
    scfg.queueDepth = capture_depth_for_level(n) + fb_possible;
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
        int real = r.gap_ms > (r.active - 1) * 1000.0f / out_hz;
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
    uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    if (late_events != adapt_seen) {
        adapt_seen = late_events; adapt_calm = now;
        if (buf_mode == 2 && !depth_fixed && buf_level < 4) { set_level(buf_level + 1); printf("late frame: buffering deepened to %u frames\n", frames_for_level(buf_level)); fflush(stdout); }
    } else if (buf_mode == 2 && !depth_fixed && buf_level > (cur_out ? 1 : 0) && now - adapt_calm > 90000000000ull) {
        adapt_calm = now; set_level(buf_level - 1); printf("calm for 90 s: buffering relaxed to %u frames\n", frames_for_level(buf_level)); fflush(stdout);
    }
    for (int i = 0; i < active_slots; i++)                          // wake any spare slot that is now needed
        if (slots[i].parked && !slots[i].busy && running && !paused) { slots[i].parked = 0; submit_pair(&slots[i]); }
}

int fl_tick(void) {
    if (!running) return 0;
    adapt_buffering();
    check_link();
    ++tint_poll;
    update_tint();
    if (tint_poll > 12 && tint_poll % 4 == 1 && vdisplay) {      // did the user pick another resolution in Displays settings?
        CGDisplayModeRef dm = CGDisplayCopyDisplayMode(vdisplay.displayID);
        if (dm) {
            unsigned w = (unsigned)CGDisplayModeGetWidth(dm), hh = (unsigned)CGDisplayModeGetHeight(dm);
            unsigned hz = (unsigned)(CGDisplayModeGetRefreshRate(dm) + 0.5);
            CGDisplayModeRelease(dm);
            if (w != desk_w || hh != desk_h || (hz && hz != cur_hz))
                for (int k = 0; k < navail; k++)
                    if (avail[k].hd == w && avail[k].vd == hh && (!hz || mode_hz(&avail[k]) == hz)) { snprintf(req_mode, sizeof req_mode, "%s", avail[k].name); printf("resolution changed to %s in Displays settings\n", req_mode); return -3; }
        }
    }
    if (dev_gone) return -1;
    if (cap_dead) return -2;
    // The chip reports changes on its interrupt endpoint. A TV in standby stays "connected"; a pulled cable does not.
    if (chip_total != mon_reports) {
        mon_reports = chip_total;
        uint32_t st = fl_rd(0x8000);
        if (io_err) return -1;
        if (st & 1) mon_seen = 1;
        else if (mon_seen) { printf("monitor unplugged from the adapter\n"); fflush(stdout); return -4; }
    }
    if (!drive_checked && frames_done > 180 && eject_state != EJECT_RUNNING) hide_drive();   // about three seconds of picture; never a second eject on top of one
    if (frames_done) dead_starts = 0;
    if (frames_done != tk_last) {
        if (tk_stalled && tk_attempts) { printf("  recovered (attempt %d)\n", tk_attempts); fflush(stdout); }
        tk_last = frames_done; tk_stalled = 0; tk_attempts = 0;
        return 0;
    }
    tk_stalled++;
    if (tk_stalled >= 2 && (tk_stalled - 2) % 4 == 0 && tk_attempts < 8) {
        // counted by the fast watchdog and no frame since: the same stall
        if (!tk_attempts && stall_counted != frames_done + 1) { stall_events++; printf("  !! USB stall #%d; restarting stream\n", stall_events); dump_stalled(stall_events); diag_state("at the stall"); }
        tk_attempts++;
        io_err = 0;
        fl_upd(R_PXCLK, 1u << 12, 1u << 12);     // clear the line-buffer flags
        if (io_err) return -1;
        pthread_mutex_lock(&wd_mu); restart_stream(); pthread_mutex_unlock(&wd_mu);
        fflush(stdout);
    }
    if (tk_stalled > stuck_limit(frames_done, dead_starts)) {     // ask for a full restart
        if (!frames_done) { dead_starts++; printf("  no frame since the stream started\n"); diag_state("giving up on a dead start"); }
        return -2;
    }
    return 0;
}

void fl_stats(unsigned long *sent, unsigned long *cap_frames, unsigned long *usb_errors, int *stalls) {
    if (sent) *sent = frames_done;
    if (cap_frames) *cap_frames = captured;
    if (usb_errors) *usb_errors = stream_errors;
    if (stalls) *stalls = stall_events;
}
