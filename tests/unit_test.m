// Checks that need no adapter and no GPU: the update check's version comparison, the modes offered from a monitor's
// EDID (made-up bytes), the USB 2.0 mode limit, and the order of the fallback steps on a weak link.
// Run with `make unit-test` (also part of `make check`).
#include "../engine.m"
#include "../app/version.h"

static int failed, ran;
#define CHECK(cond) do { ran++; if (!(cond)) { failed++; printf("FAIL %s:%d: %s\n", __FILE__, __LINE__, #cond); } } while (0)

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

int main(void) {
    @autoreleasepool {
        test_versions(); test_modes(); test_weak_link();
    }
    printf("%d checks, %d failed\n", ran, failed);
    return failed != 0;
}
