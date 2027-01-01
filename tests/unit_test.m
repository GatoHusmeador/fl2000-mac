// Checks that need no adapter and no GPU: the update check's version comparison, the modes offered from a monitor's
// EDID (made-up bytes), the USB 2.0 mode limit, the order of the fallback steps on a weak link, the handling of
// stalled streams, the compressed stream (written by the engine, read back by a small decoder), log trimming and
// the stall counters.
// Run with `make unit-test` (also part of `make check`).
// The USB calls the stream code makes are replaced by fakes, so no device is ever touched.
#include <libusb.h>
#include <string.h>
static int fake_submit(struct libusb_transfer *t);
static int fake_control(libusb_device_handle *d, uint8_t type, uint8_t req, uint16_t val, uint16_t reg, unsigned char *b, uint16_t len, unsigned ms) {
    if (type & 0x80) memset(b, 0, len);
    return len;
}
#define libusb_submit_transfer(t) fake_submit(t)
#define libusb_cancel_transfer(t) ((void)(t), 0)
#define libusb_clear_halt(h, ep) ((void)(h), 0)
#define libusb_control_transfer fake_control
#include "../engine.m"
#include "../app/version.h"
#include "../app/logtrim.h"

static int failed, ran;
#define CHECK(cond) do { ran++; if (!(cond)) { failed++; fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #cond); } } while (0)

static struct libusb_transfer *sent_log[64];
static int nsent, fail_zlp;
static int fake_submit(struct libusb_transfer *t) {
    if (fail_zlp && t->callback == zlp_cb) return LIBUSB_ERROR_IO;
    if (nsent < 64) sent_log[nsent++] = t;
    return 0;
}
static int times_sent(int i) { int n = 0; for (int k = 0; k < nsent; k++) if (sent_log[k] == slots[i].frame[0]) n++; return n; }

static int has_mode(const char *name) {
    for (int i = 0; i < navail; i++) if (!strcmp(avail[i].name, name)) return 1;
    return 0;
}

static void test_versions(void) {
    CHECK(fl_compare_versions(@"0.4.10", @"0.4.9") > 0);        // numbers, not text
    CHECK(fl_compare_versions(@"0.4.9", @"0.4.10") < 0);
    CHECK(fl_compare_versions(@"v0.5.0", @"0.4.9") > 0);          // a leading v is ignored
    CHECK(fl_compare_versions(@"0.4.9", @"0.4.9") == 0);
    CHECK(fl_compare_versions(@"0.4.9-beta", @"0.4.9") == 0);     // a suffix is ignored
    CHECK(fl_compare_versions(@"1.0", @"0.9.9") > 0);
    CHECK(fl_compare_versions(@"0.4", @"0.4.0") == 0);            // a missing part counts as 0
    CHECK(fl_compare_versions(@"0.4.1", @"0.4") > 0);
}

// A made-up EDID: header, one detailed timing (1080p60), a CEA block listing 720p60 and 1080p50 by code,
// and the established-timing bit for 1024x768 at 60.
static void make_edid(void) {
    memset(&edid, 0, sizeof edid); memset(edid_raw, 0, sizeof edid_raw);
    static const uint8_t hdr[8] = {0, 255, 255, 255, 255, 255, 255, 0};
    memcpy(edid_raw, hdr, 8);
    edid.valid = 1;
    edid_raw[36] = 0x08;                                       // 1024x768 at 60
    static const uint8_t d1080[18] = {0x02, 0x3a, 0x80, 0x18, 0x71, 0x38, 0x2d, 0x40, 0x58, 0x2c, 0x45, 0x00, 0, 0, 0, 0, 0, 0x1e};
    memcpy(edid_raw + 54, d1080, 18);
    edid_raw[126] = 1;
    edid_raw[128] = 0x02; edid_raw[130] = 8;                  // CEA block: data starts at 132, ends before 128 + 8
    edid_raw[132] = (2 << 5) | 3; edid_raw[133] = 4; edid_raw[134] = 31; edid_raw[135] = 0;   // video block: VIC 4 (not listed here), 31 (1080p50)
}

static void test_modes(void) {
    usb2 = 0; make_edid(); build_modes();
    CHECK(has_mode("1080p"));                                   // the EDID's 1080p60 keeps the built-in name
    CHECK(!has_mode("720p"));                                   // not listed by this EDID, so not offered
    CHECK(!has_mode("480p"));                                   // built-in modes the EDID does not list are not offered
    CHECK(!has_mode("1600x900") && !has_mode("1344x1008"));
    CHECK(has_mode("1024x768"));                                // from the established-timing bit
    CHECK(has_mode("1920x1080@50"));                            // from the video data block
    int n = navail;
    build_modes();
    CHECK(navail == n);                                        // building twice does not add duplicates
    CHECK(!has_mode("1080p30") && !has_mode("1080p40") && !has_mode("1080p50"));   // fallback-only modes are never offered

    edid.valid = 0; build_modes();                              // no EDID: only the built-in modes
    CHECK(has_mode("1080p") && has_mode("720p") && has_mode("480p") && !has_mode("1024x768"));

    // The last step of the weak-link ladder: 720p60 if the monitor lists it, else the largest listed mode below it.
    struct mode lr;
    CHECK(last_resort_mode(&lr) && !strcmp(lr.name, "720p"));   // no EDID
    make_edid(); build_modes();
    CHECK(last_resort_mode(&lr) && !strcmp(lr.name, "1024x768"));   // 720p not listed: 1024x768 is the largest below it
    add_mode(modes[0]);                                         // the monitor now lists 720p60
    CHECK(last_resort_mode(&lr) && !strcmp(lr.name, "720p"));
    make_edid(); edid_raw[36] = 0; build_modes();               // only 1080p modes listed: nothing below 720p
    CHECK(!last_resort_mode(&lr));

    usb2 = 1; make_edid(); build_modes();                       // USB 2.0 carries 720p60 at most
    for (int i = 0; i < navail; i++) CHECK(avail[i].hd * avail[i].vd <= 1280 * 720 && mode_hz(&avail[i]) <= 60);
    CHECK(!has_mode("1080p")); CHECK(has_mode("1024x768"));
    usb2 = 0;
}

static void setup_outputs(void) {
    for (int o = 0; o < NOUT; o++) {
        out_ok[o] = 0;
        for (unsigned i = 0; i < sizeof modes / sizeof *modes; i++) if (!strcmp(modes[i].name, outs[o].mode)) out_mode[o] = modes[i];
        mode_quiet = 1; out_ok[o] = !mode_calc(&out_mode[o], &out_pll[o]); mode_quiet = 0;
    }
}

static void test_weak_link(void) {
    edid.valid = 0;                                             // no EDID: the saved settings decide, as before
    setup_outputs();
    cur_out = OUT_FULL;
    double full = out_need(OUT_FULL);
    CHECK(full > 370e6 && full < 380e6);                       // 1080p60 raw 24-bit: about 373 MB/s

    weak_give_up = FL_GIVE_UP_SPEED; weak_50 = weak_40 = 1;
    CHECK(pick_output(out_need(OUT_50) * 1.2) == OUT_50);       // enough for 50 Hz: take it
    CHECK(pick_output(out_need(OUT_40) * 1.2) == OUT_40);       // not enough for 50, enough for 40
    CHECK(pick_output(out_need(OUT_30) * 1.2) == OUT_30);
    CHECK(pick_output(1e6) == OUT_720);                          // very slow: the safety net, the smallest
    weak_50 = 0;
    CHECK(pick_output(out_need(OUT_50) * 1.2) == OUT_40);       // 50 Hz not allowed
    weak_40 = 0;
    CHECK(pick_output(out_need(OUT_40) * 1.2) == OUT_30);       // neither allowed
    CHECK(pick_output(out_need(OUT_30) * 0.9) == OUT_720);      // below the 5% headroom for 30: smaller one

    cur_out = OUT_30;                                           // never "step down" to something that needs more
    CHECK(pick_output(1e9) == OUT_720);

    weak_give_up = FL_USE_COMPRESSION; cur_out = OUT_FULL;      // the compressed ladder goes down one step each time
    int seq[8], n = 0;
    for (int o = pick_output(0); o >= 0 && n < 8; o = pick_output(0)) { seq[n++] = o; cur_out = o; }
    CHECK(n == 5 && seq[0] == OUT_C60 && seq[1] == OUT_C50 && seq[2] == OUT_C40 && seq[3] == OUT_C30 && seq[4] == OUT_720);
    CHECK(pick_output(0) == -1);                                // nothing below 720p raw

    weak_give_up = FL_GIVE_UP_COLOR; cur_out = OUT_FULL;
    CHECK(pick_output(out_need(OUT_16) * 1.2) == OUT_16);       // 16-bit color at 60 Hz first
    cur_out = OUT_FULL; weak_give_up = FL_GIVE_UP_SPEED; weak_50 = weak_40 = 0;
}

// A range limits descriptor (tag 0xFD) in the second descriptor slot: vertical Hz, horizontal kHz, maximum pixel clock in 10 MHz.
static void set_ranges(unsigned vmin, unsigned vmax, unsigned hmin, unsigned hmax, unsigned clk10) {
    uint8_t *d = edid_raw + 72; memset(d, 0, 18);
    d[3] = 0xfd; d[5] = vmin; d[6] = vmax; d[7] = hmin; d[8] = hmax; d[9] = clk10; d[10] = 1;
    parse_range_limits();
}
static void test_edid_fallback(void) {
    usb2 = 0;
    make_edid(); build_modes(); parse_range_limits();           // lists 1080p50 only, no range limits
    CHECK(monitor_takes(50) == 1 && monitor_takes(40) == 0 && monitor_takes(30) == 0);
    setup_outputs(); cur_out = OUT_FULL; weak_give_up = FL_GIVE_UP_SPEED;
    weak_50 = weak_40 = 0;                                      // the saved settings no longer matter when there is an EDID
    CHECK(pick_output(out_need(OUT_50) * 1.2) == OUT_50);
    CHECK(pick_output(out_need(OUT_30) * 1.2) == OUT_720);      // 40 and 30 Hz are not taken: straight to 720p
    weak_give_up = FL_USE_COMPRESSION;
    cur_out = OUT_C60; CHECK(pick_output(0) == OUT_C50);        // the compressed ladder skips what the monitor does not take
    cur_out = OUT_C50; CHECK(pick_output(0) == OUT_720);
    weak_give_up = FL_GIVE_UP_SPEED; cur_out = OUT_FULL;

    make_edid(); edid_raw[130] = 4;                             // no video block: the mode list has no 1080p50
    set_ranges(48, 75, 30, 83, 17); build_modes();
    CHECK(monitor_takes(50) == 1);                              // inside the range limits
    CHECK(monitor_takes(40) == 0 && monitor_takes(30) == 0);    // below the lowest refresh rate
    set_ranges(30, 75, 30, 90, 14);                             // pixel clock limit 140 MHz: 1080p50 needs 148.5
    CHECK(monitor_takes(50) == 0 && monitor_takes(40) == 1 && monitor_takes(30) == 1);
    set_ranges(30, 75, 30, 40, 17);                             // line rate up to 40 kHz: 1080p30 (34 kHz) fits, 40 Hz (45 kHz) does not
    CHECK(monitor_takes(30) == 1 && monitor_takes(40) == 0);
    make_edid(); edid_raw[130] = 4; set_ranges(0, 45, 30, 83, 17); edid_raw[72 + 4] = 0x02; parse_range_limits();   // maximum + 255
    CHECK(edid.vmax == 300 && edid.vmin == 0);

    edid.valid = 0;                                             // no EDID: unknown, the saved setting decides
    CHECK(monitor_takes(50) == -1);
    setup_outputs(); weak_50 = 1; weak_40 = 0; cur_out = OUT_FULL;
    CHECK(pick_output(out_need(OUT_50) * 1.2) == OUT_50);
    CHECK(pick_output(out_need(OUT_30) * 1.2) == OUT_30);
    weak_50 = weak_40 = 0;
}

// Three slots, one frame buffer, everything submitted.
static void setup_stream(void) {
    static uint8_t pix[64];
    nslots = active_slots = 3; nch = 1; latest = 0; bufs[0] = pix; buflen[0] = sizeof pix; out_hz = 60;
    memset(users, 0, sizeof users); inflight = 0; nsent = 0; fail_zlp = 0; running = 1; paused = 0; dev_gone = 0;
    for (int i = 0; i < nslots; i++) {
        if (!slots[i].frame[0]) { slots[i].frame[0] = libusb_alloc_transfer(0); slots[i].zlp = libusb_alloc_transfer(0); slots[i].zlp->callback = zlp_cb; }
        slots[i].busy = slots[i].parked = 0;
        submit_pair(&slots[i]);
    }
}

// A pause or a restart that times out must leave the slots still in flight alone.
static void test_stuck_transfers(void) {
    setup_stream();
    CHECK(users[0] == 3 && inflight == 3);
    paused = 1; frame_done(&slots[1], XF_OK); frame_done(&slots[2], XF_OK);
    CHECK(!pause_stream());                                     // slot 0 never comes back
    resume_stream();
    CHECK(times_sent(0) == 1 && times_sent(1) == 2 && times_sent(2) == 2);
    CHECK(users[0] == 3 && inflight == 3);

    restart_stream();                                           // nothing comes back: nothing may be sent again
    CHECK(times_sent(0) == 1 && times_sent(1) == 2 && times_sent(2) == 2);
    CHECK(users[0] == 3 && inflight == 3);

    frame_done(&slots[0], XF_CANCELLED);                        // it comes back late: woken by the next tick
    CHECK(times_sent(0) == 1 && users[0] == 2 && inflight == 2);
    adapt_buffering();
    CHECK(times_sent(0) == 2 && users[0] == 3 && inflight == 3);
    adapt_buffering();
    CHECK(times_sent(0) == 2);

    setup_stream();                                             // the closing transfer cannot be queued
    frame_done(&slots[0], XF_OK);                               // (resubmits, running)
    paused = 1; frame_done(&slots[0], XF_OK); paused = 0;
    fail_zlp = 1; submit_pair(&slots[0]); fail_zlp = 0;
    int n = nsent; submit_pair(&slots[0]);
    CHECK(nsent == n && users[0] == 3 && inflight == 2);        // its frame is queued: the slot and buffer stay taken
    running = 0; inflight = 0; bufs[0] = NULL;
}

// A stream that lets no frame through is stalled, not slow.
static void test_stalled_is_not_slow(void) {
    CHECK(stream_stalled(5000000000ull, 0));                    // no frame at all
    CHECK(stream_stalled(5000000000ull, 4000000000ull));
    CHECK(!stream_stalled(5000000000ull, 4900000000ull));
    CHECK(!stream_stalled(5000000000ull, 5000000001ull));       // finished after the clock was read

    fb_possible = 1; weak_from = 0; dev_gone = 0; frames_done = 0; stall_events = 0; stream_errors = 0; cur_out = OUT_FULL; out_hz = 60;
    uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    chk_at = now - 2000000000ull; chk_frames = 0; chk_errors = 0; chk_stalls = 0; chk_slow = 1; t_last_done = 0;
    check_link();
    CHECK(!chk_at && !chk_slow);
    chk_at = now - 2000000000ull; t_last_done = now; stream_errors = 1; frames_done = 10;   // a failed transfer: a new window
    check_link();
    CHECK(chk_at >= now && chk_errors == 1 && cur_out == OUT_FULL);
    fb_possible = 0; chk_at = 0;
}

// Ticks until fl_tick() asks for a full restart, for a stream that never completes a frame.
static int ticks_to_restart(void) {
    tick_reset(); frames_done = 0;
    for (int n = 1; n <= 200; n++) if (fl_tick() == -2) return n;
    return 0;
}
static void test_drive_first(void) {
    // drive_step(fresh, present, mounted, refused, eject, waited_ms, since_ms)
    CHECK(drive_step(1, 0, 0, 0, EJECT_NONE, 0, 0) == DRIVE_WAIT && drive_step(1, 0, 0, 0, EJECT_NONE, DRIVE_APPEAR_CAP_MS, 0) == DRIVE_GO);
    CHECK(drive_step(1, 1, 0, 0, EJECT_NONE, DRIVE_APPEAR_CAP_MS, 0) == DRIVE_WAIT);    // there, but macOS still reads it
    CHECK(drive_step(1, 1, 0, 0, EJECT_NONE, DRIVE_BUSY_CAP_MS, 0) == DRIVE_GO);
    CHECK(drive_step(1, 1, 0, 1, EJECT_NONE, 500, 0) == DRIVE_WAIT && drive_step(1, 1, 0, 1, EJECT_NONE, 500, DRIVE_SETTLE_MS) == DRIVE_GO);
    CHECK(drive_step(1, 1, 1, 0, EJECT_NONE, 500, 0) == DRIVE_EJECT && drive_step(0, 1, 1, 0, EJECT_NONE, 0, 0) == DRIVE_EJECT);
    CHECK(drive_step(1, 1, 1, 1, EJECT_NONE, 500, 0) == DRIVE_EJECT);                   // refused once, mounted all the same
    CHECK(drive_step(0, 1, 0, 0, EJECT_NONE, 0, 0) == DRIVE_GO && drive_step(0, 0, 0, 0, EJECT_NONE, 0, 0) == DRIVE_GO);
    CHECK(drive_step(1, 1, 1, 0, EJECT_RUNNING, 500, 0) == DRIVE_WAIT && drive_step(1, 1, 1, 0, EJECT_RUNNING, DRIVE_EJECT_CAP_MS, 0) == DRIVE_GO);
    CHECK(drive_step(1, 0, 0, 0, EJECT_DONE, 500, 0) == DRIVE_WAIT && drive_step(1, 0, 0, 0, EJECT_DONE, 500, DRIVE_SETTLE_MS) == DRIVE_GO);
}
static void test_dead_start(void) {
    CHECK(dead_at_link_check(0, 0) && dead_at_link_check(0, DEAD_START_TRIES - 1));
    CHECK(!dead_at_link_check(0, DEAD_START_TRIES) && !dead_at_link_check(1, 0));
    io_err = 1; CHECK(fl_usb_failed()); io_err = 0; dev_gone = 1; CHECK(fl_usb_failed()); dev_gone = 0; CHECK(!fl_usb_failed());
    usb_failed = 1; CHECK(fl_usb_failed()); usb_failed = 0;   // survives stop() clearing io_err: the 2 s retry
    CHECK(!reg_retry(4, 1)); CHECK(reg_retry(LIBUSB_ERROR_IO, 1)); CHECK(reg_retry(LIBUSB_ERROR_TIMEOUT, REG_TRIES - 1));
    CHECK(!reg_retry(LIBUSB_ERROR_IO, REG_TRIES)); CHECK(!reg_retry(LIBUSB_ERROR_NO_DEVICE, 1));
    CHECK(stuck_limit(0, 0) == DEAD_START_TICKS && stuck_limit(0, DEAD_START_TRIES) == STUCK_TICKS && stuck_limit(1, 0) == STUCK_TICKS);
    running = 1; nslots = 0; compressed = 0; drive_checked = 1; dev_gone = 0; cap_dead = 0; inflight = 0; dead_starts = 0;
    CHECK(ticks_to_restart() == DEAD_START_TICKS + 1);
    CHECK(ticks_to_restart() == DEAD_START_TICKS + 1);
    CHECK(ticks_to_restart() == STUCK_TICKS + 1);               // not for ever
    tick_reset(); frames_done = 100; fl_tick();                 // a stream that works
    CHECK(!dead_starts && !tk_attempts);
    int n = 0; while (fl_tick() != -2 && n < 200) n++;          // then stops: the usual 20 s
    CHECK(n == STUCK_TICKS);
    CHECK(tk_attempts > 0);
    tick_reset();                                               // a new stream starts from nothing
    CHECK(!tk_attempts && !tk_stalled && !tk_last);
    running = 0; compressed = 1;
}

// A stall the fast watchdog has counted is not counted again by fl_tick(); one after more frames is.
static void test_stall_count(void) {
    running = 1; paused = 0; nslots = 0; compressed = 0; drive_checked = 1; dev_gone = 0; cap_dead = 0;
    tick_reset(); stall_events = 0; frames_done = 100; fw_armed_at = 0; fastwd_ms = 60; inflight = 1;
    t_last_done = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - 1000000000ull;
    pthread_t wd; pthread_create(&wd, NULL, fast_watchdog, NULL);
    for (int i = 0; i < 300 && !stall_events; i++) usleep(10000);
    running = 0; pthread_join(wd, NULL); running = 1; inflight = 0;
    CHECK(stall_events == 1);
    for (int i = 0; i < 8; i++) fl_tick();                      // it does not recover
    CHECK(tk_attempts > 0 && stall_events == 1);
    frames_done = 200; fl_tick();                               // it does, then stalls again
    for (int i = 0; i < 3; i++) fl_tick();
    CHECK(stall_events == 2);
    running = 0; compressed = 1; fw_restart_at = 0;
}

// ---- compressed stream ----
// The reference decoder: undo the swap of the two dwords in every 8 bytes, then read 2-byte units (15-bit color) or
// 3-byte units (24-bit) until the picture is full. A unit with the top bit set is one pixel; otherwise it repeats the
// pixel before it that many more times.
struct decoded { unsigned pixels, used; int ends_literal, overrun, padded; };
static struct decoded decode(const uint8_t *s, unsigned len, int unit, uint32_t *px, unsigned want) {
    struct decoded d = {0};
    if (len % 8) return d;
    uint8_t *t = malloc(len);
    for (unsigned i = 0; i < len; i += 8) { memcpy(t + i, s + i + 4, 4); memcpy(t + i + 4, s + i, 4); }
    uint32_t prev = 0, top = 1u << (unit * 8 - 1);
    while (d.used + unit <= len && d.pixels < want) {
        uint32_t u = t[d.used] | t[d.used + 1] << 8 | (unit == 3 ? (uint32_t)t[d.used + 2] << 16 : 0);
        d.used += unit;
        d.ends_literal = (u & top) != 0;
        if (u & top) { prev = u & (top - 1); px[d.pixels++] = prev; continue; }
        unsigned c = u;
        if (!d.pixels) d.overrun = 1;                       // a repeat count with no pixel before it
        while (c && d.pixels < want) { px[d.pixels++] = prev; c--; }
        if (c) d.overrun = 1;                               // more pixels than the picture holds
    }
    // after the picture: only the filler up to the next multiple of 8 bytes, every byte 0x80
    d.padded = len == ((d.used + 7) & ~7u);
    for (unsigned i = d.used; i < len; i++) if (t[i] != 0x80) d.padded = 0;
    free(t);
    return d;
}
// What a 24-bit unit holds: blue, green, and red without its lowest bit (bit 23 of the unit marks a literal).
static uint32_t wire24(uint32_t px) { return (px & 0xffff) | (px >> 17 & 0x7f) << 16; }

// Equal neighbors become runs; the engine's own functions write the units, the ending and the dword swap.
static unsigned encode_picture(const uint32_t *px, unsigned n, int unit, uint8_t *out) {
    unsigned m = 0;
    for (unsigned i = 0, j; i < n; i = j) {
        for (j = i + 1; j < n && px[j] == px[i]; j++) ;
        if (unit == 3) m = j == n ? put_run24_end(out, m, px[i], j - i) : put_run24(out, m, px[i], j - i);
        else m = j == n ? put_run_end((uint16_t *)out, m, px[i], j - i) : put_run((uint16_t *)out, m, px[i], j - i);
    }
    return unit == 3 ? finish_stream24(out, m) : finish_stream((uint16_t *)out, m);
}

static void check_stream(const uint8_t *s, unsigned len, int unit, const uint32_t *want, unsigned n) {
    uint32_t *got = malloc(n * sizeof *got);
    struct decoded d = decode(s, len, unit, got, n);
    CHECK(len % 8 == 0);
    CHECK(d.pixels == n);
    unsigned wrong = 0;
    for (unsigned i = 0; i < d.pixels; i++) if (got[i] != (unit == 3 ? wire24(want[i]) : want[i])) wrong++;
    CHECK(wrong == 0);
    CHECK(!d.overrun);
    CHECK(d.ends_literal);                                     // the chip needs the last unit to be a pixel
    CHECK(d.padded);
    free(got);
}

static void test_stream_round_trip(void) {
    for (int unit = 2; unit <= 3; unit++) {
        uint32_t mask = unit == 3 ? 0xfeffff : 0x7fff;          // B | G << 8 | R << 16, or 15-bit
        // a made-up picture: noise, short runs of 1 to 4, flat bars, and a flat tail longer than one 16-bit count holds
        unsigned n = 320 * 180, r = 12345;
        uint32_t *px = malloc(n * sizeof *px);
        for (unsigned i = 0; i < n; i++) {
            r = r * 1103515245 + 12345;
            px[i] = (i < 4000 ? r >> 7 : i < 8000 ? (i / (1 + i / 1000 % 4)) * 2654435761u >> 7 : i < 20000 ? (i / 320) * 40503u : 0x5a3c) & mask;
        }
        uint8_t *out = malloc((size_t)n * 3 + 16);
        check_stream(out, encode_picture(px, n, unit, out), unit, px, n);
        // every small size, with the last run 1, 2 or 3 long: all the ways a stream can meet the 8-byte boundary
        for (unsigned len = 1; len <= 40; len++)
            for (unsigned tail = 1; tail <= 3 && tail <= len; tail++) {
                uint32_t small[40];
                for (unsigned i = 0; i < len; i++) small[i] = i < len - tail ? (i * 0x010305u) & mask : mask;
                check_stream(out, encode_picture(small, len, unit, out), unit, small, len);
            }
        free(px); free(out);
    }

    // a run too long for one repeat count is split (longer than any picture, so only the counts are checked)
    uint8_t big[64];
    unsigned len = 0x800005, n24 = put_run24_end(big, 0, 0x123456, len);
    unsigned len24 = finish_stream24(big, n24);
    uint32_t *px = malloc(len * sizeof *px);
    struct decoded d = decode(big, len24, 3, px, len);
    CHECK(d.pixels == len && !d.overrun && d.ends_literal && d.padded && px[len - 1] == wire24(0x123456));
    free(px);

    // the black frames a stream starts with, as fl_start() makes them
    unsigned saved_w = W, saved_h = H; int saved_comp24 = comp24;
    W = 1920; H = 1080;
    uint8_t *out = malloc((size_t)W * H * 3 + 16);
    uint32_t *black = calloc((size_t)W * H, sizeof *black);
    check_stream(out, finish_stream24(out, put_run24_end(out, 0, 0, W * H)), 3, black, W * H);
    check_stream(out, finish_stream((uint16_t *)out, put_run_end((uint16_t *)out, 0, 0, W * H)), 2, black, W * H);
    W = 1280; H = 720;                                          // USB 2: written in short runs, about as big as a real frame
    for (int c = 0; c <= 1; c++) {
        comp24 = c;
        unsigned size = black_stream(out);
        CHECK(size > USB2_START_BYTES * 9 / 10 && size < USB2_START_BYTES * 11 / 10);
        check_stream(out, size, c ? 3 : 2, black, W * H);
    }
    free(out); free(black);
    W = saved_w; H = saved_h; comp24 = saved_comp24;
}

// ---- the app's log ----
static void write_file(NSString *path, size_t size) {
    [[NSMutableData dataWithLength:size] writeToFile:path atomically:NO];
}
static void test_log_trim(void) {
    char tmpl[1024];
    snprintf(tmpl, sizeof tmpl, "%sfl2000-unit.XXXXXX", NSTemporaryDirectory().fileSystemRepresentation);
    CHECK(mkdtemp(tmpl) != NULL);
    NSString *dir = @(tmpl), *log = [dir stringByAppendingPathComponent:@"test.log"];
    NSFileManager *fm = NSFileManager.defaultManager;

    fl_trim_log(log);                                           // no log yet: nothing happens
    CHECK(![fm fileExistsAtPath:log]);
    write_file(log, 1000000);                                   // at the limit: left as it is
    fl_trim_log(log);
    CHECK([[fm attributesOfItemAtPath:log error:nil] fileSize] == 1000000);
    write_file(log, 1000001);                                   // over it: removed. No old copy is kept today (TESTING.md H22).
    fl_trim_log(log);
    CHECK(![fm fileExistsAtPath:log]);
    [fm removeItemAtPath:dir error:nil];
}

// ---- stall counters ----
// Runs fn and returns what it printed.
static NSString *printed(void (^fn)(void)) {
    FILE *tmp = tmpfile();
    fflush(stdout);
    int saved = dup(1);
    dup2(fileno(tmp), 1);
    fn();
    fflush(stdout);
    dup2(saved, 1); close(saved);
    static char buf[8192];
    rewind(tmp);
    size_t n = fread(buf, 1, sizeof buf - 1, tmp);
    buf[n] = 0;
    fclose(tmp);
    return @(buf);
}
static int stalls_now(void) { int s = -1; fl_stats(NULL, NULL, NULL, &s); return s; }

// A "running" stream with no transfers, so that the watchdog code has nothing to cancel or submit.
static void fake_stream(void) {
    running = 1; paused = 0; dev_gone = 0; cap_dead = 0; io_err = 0; inflight = 0; nslots = 0;
    compressed = comp24 = 0;                                    // so that a stall does not save the stuck frame to disk
    drive_checked = 1; fb_possible = 0; stall_events = 0; frames_done = 100;
}

static void test_stall_counter(void) {
    fake_stream();
    printed(^{
        CHECK(fl_tick() == 0 && stalls_now() == 0);             // frames moved since the last call
        CHECK(fl_tick() == 0 && stalls_now() == 0);             // one quiet tick is not a stall
        CHECK(fl_tick() == 0 && stalls_now() == 1);
        int r = 0;
        for (int i = 0; i < 100 && !r; i++) r = fl_tick();
        CHECK(r == -2);                                         // gave up and asked for a full restart
        CHECK(stalls_now() == 1);                               // the retries are the same stall
        frames_done++; CHECK(fl_tick() == 0 && stalls_now() == 1);   // picture back: the count stays
        fl_tick(); fl_tick();
        CHECK(stalls_now() == 2);                               // the next one is counted again
    });

    // the fast watchdog counts one stall for one gap
    fake_stream();
    printed(^{
        inflight = 1; t_last_done = 1; fw_armed_at = 0;         // the last frame finished long ago
        pthread_t wd; pthread_create(&wd, NULL, fast_watchdog, NULL);
        for (int i = 0; i < 1000 && !fw_restart_at; i++) usleep(5000);
        usleep(1200000);                                        // the restart waits up to 1 s for the transfers
        running = 0; pthread_join(wd, NULL);
    });
    CHECK(stalls_now() == 1);
    running = 0; inflight = 0; fw_restart_at = 0; t_last_done = 0;
}

// The late-frame counts and the 5-minute summary of them. A summary once printed 18446744073709551611 (the new
// stream's count minus the old one's), so a second stream must start from zero.
static void late_frame(float gap_ms) {
    late_ring[late_n % 32] = (struct late_rec){ gap_ms, 1, 4, 100, 0, 0, 0 };
    late_n++;
}
static NSString *summary_line(void) {
    return printed(^{
        report_late();
        periodic_summary();                                     // the first call only notes the time
        summary_at -= 301000000000ull;
        periodic_summary();
    });
}
static void test_late_counters(void) {
    out_hz = 60;
    reset_late_counts();
    for (int i = 0; i < 5; i++) late_frame(100);                // longer than the queued frames cover
    for (int i = 0; i < 3; i++) late_frame(30);                 // only reported late
    CHECK([summary_line() containsString:@"5-minute summary: 5 real stalls, 3 report-only late frames"]);
    late_frame(100);
    CHECK([summary_line() containsString:@"5-minute summary: 1 real stalls, 0 report-only late frames"]);   // since the last one

    reset_late_counts();                                        // what fl_start() does for a new stream
    CHECK(summary_at == 0);
    CHECK([summary_line() containsString:@"5-minute summary: 0 real stalls, 0 report-only late frames"]);
    late_frame(30);
    CHECK([summary_line() containsString:@"5-minute summary: 0 real stalls, 1 report-only late frames"]);
    reset_late_counts();
}

int main(void) {
    @autoreleasepool {
        test_versions(); test_modes(); test_weak_link(); test_edid_fallback();
        test_stream_round_trip(); test_log_trim(); test_stall_counter(); test_late_counters();
        test_stuck_transfers(); test_stalled_is_not_slow(); test_dead_start();
        test_stall_count(); test_drive_first();
    }
    printf("%d checks, %d failed\n", ran, failed);
    return failed != 0;
}
