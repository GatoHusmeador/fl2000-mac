// Checks that need no adapter and no GPU: the update check's version comparison, the modes offered from a monitor's
// EDID (made-up bytes), the USB 2.0 mode limit, the order of the fallback steps on a weak link, and the handling of
// stalled streams.
// Run with `make unit-test` (also part of `make check`).
// The USB calls the stream code makes are replaced by fakes, so no device is ever touched.
#include <libusb.h>
static int fake_submit(struct libusb_transfer *t);
#define libusb_submit_transfer(t) fake_submit(t)
#define libusb_cancel_transfer(t) ((void)(t), 0)
#define libusb_clear_halt(h, ep) ((void)(h), 0)
#define libusb_control_transfer(h, type, req, v, i, data, len, ms) (len)
#include "../engine.m"
#include "../app/version.h"

static int failed, ran;
#define CHECK(cond) do { ran++; if (!(cond)) { failed++; printf("FAIL %s:%d: %s\n", __FILE__, __LINE__, #cond); } } while (0)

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
    CHECK(drive_step(1, 0, EJECT_NONE, 0, 0) == DRIVE_WAIT && drive_step(1, 0, EJECT_NONE, DRIVE_MOUNT_CAP_MS, 0) == DRIVE_GO);
    CHECK(drive_step(1, 1, EJECT_NONE, 500, 0) == DRIVE_EJECT && drive_step(0, 1, EJECT_NONE, 0, 0) == DRIVE_EJECT);
    CHECK(drive_step(0, 0, EJECT_NONE, 0, 0) == DRIVE_GO);       // ejected earlier: no wait
    CHECK(drive_step(1, 1, EJECT_RUNNING, 500, 0) == DRIVE_WAIT && drive_step(1, 1, EJECT_RUNNING, DRIVE_MOUNT_CAP_MS, 0) == DRIVE_WAIT);
    CHECK(drive_step(1, 1, EJECT_RUNNING, DRIVE_EJECT_CAP_MS, 0) == DRIVE_GO);
    CHECK(drive_step(1, 0, EJECT_DONE, 500, 0) == DRIVE_WAIT && drive_step(1, 0, EJECT_DONE, 500, DRIVE_SETTLE_MS) == DRIVE_GO);
}
static void test_dead_start(void) {
    CHECK(dead_at_link_check(0, 0) && dead_at_link_check(0, DEAD_START_TRIES - 1));
    CHECK(!dead_at_link_check(0, DEAD_START_TRIES) && !dead_at_link_check(1, 0));
    io_err = 1; CHECK(fl_usb_failed()); io_err = 0; dev_gone = 1; CHECK(fl_usb_failed()); dev_gone = 0; CHECK(!fl_usb_failed());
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

int main(void) {
    @autoreleasepool {
        test_versions(); test_modes(); test_weak_link(); test_edid_fallback();
        test_stuck_transfers(); test_stalled_is_not_slow(); test_dead_start();
        test_stall_count(); test_drive_first();
    }
    printf("%d checks, %d failed\n", ran, failed);
    return failed != 0;
}
